-- Bokioo · 0002 · Businesses, staff, stylists, services, working hours, subscriptions
--
-- Key idea: a stylist profile belongs to the stylist (the person), not to a salon.
-- A salon is linked to a stylist through staff_memberships, which both sides accept.
-- Followers, posts and reviews attach to the stylist, so they move with the person.

-- ---------------------------------------------------------------------------
-- Categories (public, managed by platform admins)
-- ---------------------------------------------------------------------------
create table public.categories (
  id         uuid primary key default gen_random_uuid(),
  slug       text not null unique,
  name_sv    text not null,
  parent_id  uuid references public.categories (id) on delete set null,
  sort_order int not null default 0,
  is_active  boolean not null default true
);

-- ---------------------------------------------------------------------------
-- Businesses
-- ---------------------------------------------------------------------------
create table public.businesses (
  id                 uuid primary key default gen_random_uuid(),
  slug               text not null unique check (slug ~ '^[a-z0-9-]{3,60}$'),
  name               text not null,
  description        text not null default '',
  category_id        uuid references public.categories (id),
  street_address     text,
  postal_code        text,
  city               text,
  lat                double precision,
  lng                double precision,
  phone              text,
  website            text,
  cover_url          text,
  logo_url           text,
  timezone           text not null default 'Europe/Stockholm',
  auto_confirm       boolean not null default false,
  status             public.business_status not null default 'pending_review',
  is_demo            boolean not null default false,
  created_by         uuid references auth.users (id),
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now()
);
create index businesses_city_idx on public.businesses (city) where status = 'active';
create trigger businesses_updated_at before update on public.businesses
  for each row execute function public.set_updated_at();

create table public.business_members (
  business_id uuid not null references public.businesses (id) on delete cascade,
  user_id     uuid not null references auth.users (id) on delete cascade,
  role        public.business_role not null default 'staff',
  created_at  timestamptz not null default now(),
  primary key (business_id, user_id)
);
create index business_members_user_idx on public.business_members (user_id);

create or replace function public.is_business_member(p_business_id uuid, p_roles public.business_role[] default null)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.business_members m
    where m.business_id = p_business_id
      and m.user_id = auth.uid()
      and (p_roles is null or m.role = any (p_roles))
  );
$$;

create or replace function public.is_business_manager(p_business_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select public.is_business_member(p_business_id, array['owner', 'admin']::public.business_role[]);
$$;

create or replace function public.business_is_public(p_business_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.businesses where id = p_business_id and status = 'active');
$$;

-- ---------------------------------------------------------------------------
-- Stylist profiles – owned by the person
-- ---------------------------------------------------------------------------
create table public.stylist_profiles (
  id                  uuid primary key default gen_random_uuid(),
  user_id             uuid unique references auth.users (id) on delete set null,
  -- A salon may create a profile for staff who have no account yet. Only that
  -- salon can edit it until the stylist claims it (user_id is set).
  managed_by_business uuid references public.businesses (id) on delete set null,
  slug                text not null unique check (slug ~ '^[a-z0-9-]{3,60}$'),
  display_name        text not null,
  title               text not null default '',
  bio                 text not null default '',
  avatar_url          text,
  years_experience    smallint,
  is_public           boolean not null default true,
  is_demo             boolean not null default false,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now(),
  check (user_id is not null or managed_by_business is not null)
);
create trigger stylist_profiles_updated_at before update on public.stylist_profiles
  for each row execute function public.set_updated_at();

create or replace function public.is_stylist_self(p_stylist_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.stylist_profiles where id = p_stylist_id and user_id = auth.uid());
$$;

-- ---------------------------------------------------------------------------
-- Staff memberships – the link between a stylist and a salon
-- ---------------------------------------------------------------------------
create table public.staff_memberships (
  id           uuid primary key default gen_random_uuid(),
  business_id  uuid not null references public.businesses (id) on delete cascade,
  stylist_id   uuid not null references public.stylist_profiles (id) on delete cascade,
  status       public.membership_status not null default 'invited',
  starts_on    date,
  ends_on      date,
  invited_by   uuid references auth.users (id),
  accepted_at  timestamptz,
  created_at   timestamptz not null default now(),
  check (ends_on is null or starts_on is null or ends_on >= starts_on)
);
-- A stylist can have at most one active membership per salon.
create unique index staff_memberships_one_active
  on public.staff_memberships (business_id, stylist_id) where status in ('invited', 'active');

create or replace function public.stylist_works_at(p_stylist_id uuid, p_business_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.staff_memberships
    where stylist_id = p_stylist_id and business_id = p_business_id and status = 'active'
  );
$$;

-- Business invites a stylist.
create or replace function public.invite_stylist(p_business_id uuid, p_stylist_id uuid, p_starts_on date default current_date)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid;
  v_managed uuid;
begin
  if not public.is_business_manager(p_business_id) then
    raise exception 'not_allowed' using errcode = '42501';
  end if;
  select managed_by_business into v_managed from public.stylist_profiles where id = p_stylist_id
    and user_id is null;
  insert into public.staff_memberships (business_id, stylist_id, status, starts_on, invited_by, accepted_at)
  values (
    p_business_id, p_stylist_id,
    -- A profile the salon manages itself (no account yet) needs no acceptance.
    case when v_managed = p_business_id then 'active'::public.membership_status else 'invited'::public.membership_status end,
    p_starts_on, auth.uid(),
    case when v_managed = p_business_id then now() end
  )
  returning id into v_id;
  return v_id;
end;
$$;

-- Stylist accepts or declines.
create or replace function public.respond_to_membership(p_membership_id uuid, p_accept boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_stylist uuid;
begin
  select stylist_id into v_stylist from public.staff_memberships
  where id = p_membership_id and status = 'invited' for update;
  if v_stylist is null or not public.is_stylist_self(v_stylist) then
    raise exception 'not_allowed' using errcode = '42501';
  end if;
  update public.staff_memberships
     set status = case when p_accept then 'active'::public.membership_status else 'declined'::public.membership_status end,
         accepted_at = case when p_accept then now() end,
         starts_on = coalesce(starts_on, current_date)
   where id = p_membership_id;
end;
$$;

-- Either side ends a membership. The salon keeps its page and booking history;
-- the stylist keeps their profile, followers, posts and reviews.
create or replace function public.end_membership(p_membership_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  r record;
begin
  select * into r from public.staff_memberships where id = p_membership_id and status in ('invited', 'active') for update;
  if r is null or not (public.is_stylist_self(r.stylist_id) or public.is_business_manager(r.business_id)) then
    raise exception 'not_allowed' using errcode = '42501';
  end if;
  update public.staff_memberships set status = 'ended', ends_on = current_date where id = p_membership_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- Services
-- ---------------------------------------------------------------------------
create table public.services (
  id                    uuid primary key default gen_random_uuid(),
  business_id           uuid not null references public.businesses (id) on delete cascade,
  name                  text not null,
  description           text not null default '',
  duration_min          int not null check (duration_min between 5 and 600),
  price_ore             int not null check (price_ore >= 0),       -- prices in öre, incl. moms
  rebook_interval_weeks smallint check (rebook_interval_weeks between 1 and 104),
  is_active             boolean not null default true,
  sort_order            int not null default 0,
  created_at            timestamptz not null default now(),
  updated_at            timestamptz not null default now(),
  unique (id, business_id)
);
create trigger services_updated_at before update on public.services
  for each row execute function public.set_updated_at();

-- Which stylists perform which service. No rows = every active stylist at the salon.
create table public.service_stylists (
  service_id uuid not null references public.services (id) on delete cascade,
  stylist_id uuid not null references public.stylist_profiles (id) on delete cascade,
  primary key (service_id, stylist_id)
);

-- ---------------------------------------------------------------------------
-- Working hours per stylist per salon (local time of the salon)
-- ---------------------------------------------------------------------------
create table public.working_hours (
  id          uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses (id) on delete cascade,
  stylist_id  uuid not null references public.stylist_profiles (id) on delete cascade,
  weekday     smallint not null check (weekday between 1 and 7),   -- ISO 1 = Monday
  start_time  time not null,
  end_time    time not null,
  check (end_time > start_time)
);
create index working_hours_lookup on public.working_hours (stylist_id, business_id, weekday);

-- ---------------------------------------------------------------------------
-- Subscriptions (written only by the payment webhook with the service role)
-- ---------------------------------------------------------------------------
create table public.subscriptions (
  business_id          uuid primary key references public.businesses (id) on delete cascade,
  plan                 text not null default 'gratis' check (plan in ('gratis', 'bas', 'pro', 'premium')),
  status               text not null default 'active' check (status in ('trialing', 'active', 'past_due', 'cancelled')),
  current_period_end   timestamptz,
  provider_customer_id text,
  updated_at           timestamptz not null default now()
);

-- Create a business and make the caller its owner. New businesses wait for admin review.
create or replace function public.create_business(p_name text, p_slug text, p_category_id uuid default null)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid;
begin
  if auth.uid() is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;
  insert into public.businesses (name, slug, category_id, status, created_by)
  values (p_name, p_slug, p_category_id, 'pending_review', auth.uid())
  returning id into v_id;
  insert into public.business_members (business_id, user_id, role) values (v_id, auth.uid(), 'owner');
  insert into public.subscriptions (business_id) values (v_id);
  return v_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
alter table public.categories enable row level security;
alter table public.businesses enable row level security;
alter table public.business_members enable row level security;
alter table public.stylist_profiles enable row level security;
alter table public.staff_memberships enable row level security;
alter table public.services enable row level security;
alter table public.service_stylists enable row level security;
alter table public.working_hours enable row level security;
alter table public.subscriptions enable row level security;

-- categories
create policy "categories: public read" on public.categories
  for select to anon, authenticated using (is_active or public.is_platform_admin());
create policy "categories: admins write" on public.categories
  for all to authenticated using (public.is_platform_admin()) with check (public.is_platform_admin());

-- businesses
create policy "businesses: public read active" on public.businesses
  for select to anon, authenticated using (status = 'active');
create policy "businesses: members read own" on public.businesses
  for select to authenticated using (public.is_business_member(id));
create policy "businesses: admins read all" on public.businesses
  for select to authenticated using (public.is_platform_admin());
create policy "businesses: managers update" on public.businesses
  for update to authenticated using (public.is_business_manager(id)) with check (public.is_business_manager(id));
-- Inserts go through create_business(). Status changes go through admin functions (0008).

-- business_members
create policy "business_members: members read team" on public.business_members
  for select to authenticated using (public.is_business_member(business_id) or public.is_platform_admin());
create policy "business_members: managers add" on public.business_members
  for insert to authenticated with check (public.is_business_manager(business_id) and role <> 'owner');
create policy "business_members: managers update" on public.business_members
  for update to authenticated using (public.is_business_manager(business_id) and role <> 'owner')
  with check (public.is_business_manager(business_id) and role <> 'owner');
create policy "business_members: managers remove" on public.business_members
  for delete to authenticated using (public.is_business_manager(business_id) and role <> 'owner');

-- stylist_profiles
create policy "stylist_profiles: public read" on public.stylist_profiles
  for select to anon, authenticated using (is_public);
create policy "stylist_profiles: self read" on public.stylist_profiles
  for select to authenticated using (user_id = auth.uid());
create policy "stylist_profiles: managing salon read" on public.stylist_profiles
  for select to authenticated using (managed_by_business is not null and public.is_business_manager(managed_by_business));
create policy "stylist_profiles: create own" on public.stylist_profiles
  for insert to authenticated with check (
    (user_id = auth.uid() and managed_by_business is null)
    or (user_id is null and managed_by_business is not null and public.is_business_manager(managed_by_business))
  );
create policy "stylist_profiles: update own or managed" on public.stylist_profiles
  for update to authenticated
  using (user_id = auth.uid() or (user_id is null and public.is_business_manager(managed_by_business)))
  with check (user_id = auth.uid() or (user_id is null and public.is_business_manager(managed_by_business)));

-- staff_memberships: both sides can read; changes only through the functions above.
create policy "staff_memberships: public read active" on public.staff_memberships
  for select to anon, authenticated using (status = 'active' and public.business_is_public(business_id));
create policy "staff_memberships: parties read" on public.staff_memberships
  for select to authenticated using (public.is_business_member(business_id) or public.is_stylist_self(stylist_id));

-- services
create policy "services: public read" on public.services
  for select to anon, authenticated using (is_active and public.business_is_public(business_id));
create policy "services: members read" on public.services
  for select to authenticated using (public.is_business_member(business_id));
create policy "services: managers write" on public.services
  for all to authenticated using (public.is_business_manager(business_id)) with check (public.is_business_manager(business_id));

-- service_stylists
create policy "service_stylists: public read" on public.service_stylists
  for select to anon, authenticated using (true);
create policy "service_stylists: managers write" on public.service_stylists
  for all to authenticated
  using (exists (select 1 from public.services s where s.id = service_id and public.is_business_manager(s.business_id)))
  with check (exists (select 1 from public.services s where s.id = service_id and public.is_business_manager(s.business_id)));

-- working_hours: public can read (needed to understand opening hours), salon managers and the stylist write.
create policy "working_hours: public read" on public.working_hours
  for select to anon, authenticated using (public.business_is_public(business_id) or public.is_business_member(business_id));
create policy "working_hours: managers or stylist write" on public.working_hours
  for all to authenticated
  using (public.is_business_manager(business_id) or (public.is_stylist_self(stylist_id) and public.stylist_works_at(stylist_id, business_id)))
  with check (public.is_business_manager(business_id) or (public.is_stylist_self(stylist_id) and public.stylist_works_at(stylist_id, business_id)));

-- subscriptions: members read. No write policy: only the service role (payment webhook) writes.
create policy "subscriptions: members read" on public.subscriptions
  for select to authenticated using (public.is_business_member(business_id) or public.is_platform_admin());
