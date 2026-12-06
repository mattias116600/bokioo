-- Bokioo · 0001 · Foundation
-- Extensions, enums, profiles, platform admins and the helper functions every
-- RLS policy uses. All helpers are SECURITY DEFINER with an empty search_path,
-- so policies can call them without recursive RLS and without search_path tricks.

create extension if not exists btree_gist with schema extensions;
create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------------------
-- Enums
-- ---------------------------------------------------------------------------
create type public.business_role as enum ('owner', 'admin', 'staff');
create type public.business_status as enum ('draft', 'pending_review', 'active', 'suspended');
create type public.membership_status as enum ('invited', 'active', 'ended', 'declined');
create type public.booking_status as enum (
  'held',                  -- waitlist claim: slot locked for a few minutes while the customer confirms
  'pending',               -- waiting for the business to confirm
  'confirmed',
  'completed',
  'no_show',
  'cancelled_by_customer',
  'cancelled_by_business',
  'hold_expired',
  'hold_released'
);
create type public.booking_source as enum ('direct', 'waitlist', 'smart_price', 'deal', 'gift', 'business');

-- ---------------------------------------------------------------------------
-- updated_at helper
-- ---------------------------------------------------------------------------
create or replace function public.set_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- Profiles (one per auth user)
-- ---------------------------------------------------------------------------
create table public.profiles (
  id               uuid primary key references auth.users (id) on delete cascade,
  display_name     text not null default '',
  avatar_url       text,
  phone            text,
  city             text,
  -- GDPR: marketing consent is opt-in and starts unticked.
  marketing_opt_in boolean not null default false,
  is_demo          boolean not null default false,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now()
);
comment on table public.profiles is 'Private customer data. Readable by the user and by businesses the user has booked with.';

create trigger profiles_updated_at before update on public.profiles
  for each row execute function public.set_updated_at();

-- Create a profile automatically when someone signs up.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, display_name)
  values (new.id, coalesce(new.raw_user_meta_data ->> 'display_name', ''))
  on conflict (id) do nothing;
  insert into public.notification_preferences (user_id)
  values (new.id)
  on conflict (user_id) do nothing;
  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- Platform admins. Rows are added by hand with the service role (SQL editor),
-- never from the app. The frontend may hide admin screens, but every admin
-- action is re-checked here on the server.
-- ---------------------------------------------------------------------------
create table public.platform_admins (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  created_at timestamptz not null default now()
);

create or replace function public.is_platform_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.platform_admins where user_id = auth.uid());
$$;

-- ---------------------------------------------------------------------------
-- Notification preferences (created here because handle_new_user needs it)
-- ---------------------------------------------------------------------------
create table public.notification_preferences (
  user_id                 uuid primary key references auth.users (id) on delete cascade,
  weekly_digest           boolean not null default true,
  digest_weekday          smallint not null default 7 check (digest_weekday between 1 and 7), -- ISO: 7 = Sunday
  digest_hour             smallint not null default 18 check (digest_hour between 0 and 23),
  deal_push               boolean not null default true,
  max_deal_push_per_day   smallint not null default 1 check (max_deal_push_per_day between 0 and 3),
  last_minute_push        boolean not null default true,
  waitlist_sms            boolean not null default false,
  quiet_hours_start       time not null default '21:00',
  quiet_hours_end         time not null default '08:00',
  updated_at              timestamptz not null default now()
);

create trigger notification_preferences_updated_at before update on public.notification_preferences
  for each row execute function public.set_updated_at();

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
alter table public.profiles enable row level security;
alter table public.platform_admins enable row level security;
alter table public.notification_preferences enable row level security;

create policy "profiles: read own" on public.profiles
  for select to authenticated using (id = auth.uid());
create policy "profiles: update own" on public.profiles
  for update to authenticated using (id = auth.uid()) with check (id = auth.uid());
create policy "profiles: admins read" on public.profiles
  for select to authenticated using (public.is_platform_admin());
-- (businesses reading their customers' profiles is added in 0003, after bookings exist)

create policy "platform_admins: admins read" on public.platform_admins
  for select to authenticated using (public.is_platform_admin());

create policy "notification_preferences: own" on public.notification_preferences
  for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

-- Table and column privileges (who may touch which columns at all) are set in
-- the last migration, 20261206000009_grants.sql.
