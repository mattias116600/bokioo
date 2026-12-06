-- Bokioo · 0006 · Waitlist where the first tap wins
--
--  1. A customer joins a queue (stylist or service, days, time of day). Expires after 30 days.
--  2. When a future booking is cancelled, a waitlist_offer is created if anyone matches.
--     An Edge Function (database webhook on insert) notifies every matching entry at once.
--  3. The first to tap calls claim_waitlist_offer(): an atomic 5-minute hold in the
--     database. The timer the customer sees is that real hold.
--  4. Confirm -> booking. Release or timeout -> the offer opens again for the queue.
--  5. Unclaimed after 2 h -> handed over to smart pricing (the slot is simply free again).
-- Customers in the queue are shown to salons as first name + initial only.

create table public.waitlist_entries (
  id                    uuid primary key default gen_random_uuid(),
  customer_id           uuid not null references auth.users (id) on delete cascade,
  customer_display_name text not null,
  business_id           uuid not null references public.businesses (id) on delete cascade,
  service_id            uuid not null references public.services (id) on delete cascade,
  stylist_id            uuid references public.stylist_profiles (id) on delete cascade,  -- null = anyone
  weekdays              smallint[] not null default '{1,2,3,4,5,6,7}',
  time_windows          text[] not null default '{morning,afternoon,evening}'
                        check (time_windows <@ array['morning', 'afternoon', 'evening']::text[] and cardinality(time_windows) > 0),
  notify_sms            boolean not null default false,
  status                text not null default 'active' check (status in ('active', 'fulfilled', 'left', 'expired')),
  expires_at            timestamptz not null default now() + interval '30 days',
  created_at            timestamptz not null default now()
);
create unique index waitlist_one_active_per_target
  on public.waitlist_entries (customer_id, service_id, coalesce(stylist_id, '00000000-0000-0000-0000-000000000000'::uuid))
  where status = 'active';
create index waitlist_match_idx on public.waitlist_entries (business_id, status);

create table public.waitlist_offers (
  id                 uuid primary key default gen_random_uuid(),
  business_id        uuid not null references public.businesses (id) on delete cascade,
  service_id         uuid not null references public.services (id) on delete cascade,
  stylist_id         uuid not null references public.stylist_profiles (id) on delete cascade,
  starts_at          timestamptz not null,
  ends_at            timestamptz not null,
  source_booking_id  uuid references public.bookings (id) on delete set null,
  status             text not null default 'open'
                     check (status in ('open', 'held', 'claimed', 'released_to_smart_price', 'expired')),
  held_booking_id    uuid references public.bookings (id) on delete set null,
  notified_count     int not null default 0,
  open_until         timestamptz not null default now() + interval '2 hours',
  created_at         timestamptz not null default now()
);
create index waitlist_offers_open_idx on public.waitlist_offers (status, open_until);

-- Which time window a local time falls in.
create or replace function public.time_window_of(p_t time)
returns text
language sql
immutable
set search_path = ''
as $$
  select case when p_t < '12:00' then 'morning' when p_t < '17:00' then 'afternoon' else 'evening' end;
$$;

create or replace function public.entry_matches_offer(e public.waitlist_entries, o public.waitlist_offers)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select e.status = 'active' and e.expires_at > now()
     and e.business_id = o.business_id and e.service_id = o.service_id
     and (e.stylist_id is null or e.stylist_id = o.stylist_id)
     and extract(isodow from (o.starts_at at time zone b.timezone))::smallint = any (e.weekdays)
     and public.time_window_of((o.starts_at at time zone b.timezone)::time) = any (e.time_windows)
  from public.businesses b where b.id = o.business_id;
$$;

-- For the notification Edge Function (service role only – execute revoked from app roles).
create or replace function public.waitlist_offer_recipients(p_offer_id uuid)
returns table (customer_id uuid, notify_sms boolean)
language sql
stable
security definer
set search_path = ''
as $$
  select e.customer_id, e.notify_sms
  from public.waitlist_offers o
  join public.waitlist_entries e on public.entry_matches_offer(e, o)
  where o.id = p_offer_id;
$$;

-- Queue size per stylist – public, numbers only.
create or replace function public.waitlist_count(p_stylist_id uuid)
returns bigint
language sql
stable
security definer
set search_path = ''
as $$
  select count(*) from public.waitlist_entries
  where stylist_id = p_stylist_id and status = 'active' and expires_at > now();
$$;

create or replace function public.join_waitlist(p_service_id uuid, p_stylist_id uuid default null,
                                                p_weekdays smallint[] default '{1,2,3,4,5,6,7}',
                                                p_time_windows text[] default '{morning,afternoon,evening}',
                                                p_notify_sms boolean default false)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_business uuid;
  v_name text;
  v_id uuid;
begin
  if auth.uid() is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;
  select business_id into v_business from public.services where id = p_service_id and is_active;
  if v_business is null or not public.business_is_public(v_business) then
    raise exception 'service_not_available';
  end if;
  if p_stylist_id is not null and not public.stylist_works_at(p_stylist_id, v_business) then
    raise exception 'stylist_not_at_business';
  end if;
  select coalesce(nullif(split_part(display_name, ' ', 1), ''), 'Kund')
         || coalesce(' ' || left(nullif(split_part(display_name, ' ', 2), ''), 1) || '.', '')
    into v_name from public.profiles where id = auth.uid();
  insert into public.waitlist_entries (customer_id, customer_display_name, business_id, service_id, stylist_id,
                                       weekdays, time_windows, notify_sms)
  values (auth.uid(), coalesce(v_name, 'Kund'), v_business, p_service_id, p_stylist_id,
          p_weekdays, p_time_windows, p_notify_sms)
  returning id into v_id;
  return v_id;
end;
$$;

-- Create an offer when a future booking is cancelled and someone is waiting.
create or replace function public.on_booking_cancelled_create_offer()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_offer public.waitlist_offers;
  v_n int;
begin
  if new.status in ('cancelled_by_customer', 'cancelled_by_business')
     and old.status in ('pending', 'confirmed')
     and new.starts_at > now() + interval '30 minutes'
     and not new.is_demo then
    v_offer.business_id := new.business_id;
    v_offer.service_id := new.service_id;
    v_offer.stylist_id := new.stylist_id;
    v_offer.starts_at := new.starts_at;
    v_offer.status := 'open';
    select count(*) into v_n from public.waitlist_entries e where public.entry_matches_offer(e, v_offer);
    if v_n > 0 then
      insert into public.waitlist_offers (business_id, service_id, stylist_id, starts_at, ends_at, source_booking_id,
                                          notified_count, open_until)
      values (new.business_id, new.service_id, new.stylist_id, new.starts_at, new.ends_at, new.id, v_n,
              least(now() + interval '2 hours', new.starts_at - interval '30 minutes'));
    end if;
  end if;
  return new;
end;
$$;

create trigger bookings_cancelled_waitlist
  after update of status on public.bookings
  for each row execute function public.on_booking_cancelled_create_offer();

-- First tap wins: atomic hold for 5 minutes.
create or replace function public.claim_waitlist_offer(p_offer_id uuid)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  o public.waitlist_offers;
  v_price int;
  v_demo boolean;
  v_booking uuid;
begin
  if auth.uid() is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;
  select * into o from public.waitlist_offers where id = p_offer_id for update;
  if o is null or o.status <> 'open' or o.open_until < now() or o.starts_at <= now() then
    raise exception 'offer_not_available';
  end if;
  if not exists (select 1 from public.waitlist_entries e
                 where e.customer_id = auth.uid() and public.entry_matches_offer(e, o)) then
    raise exception 'not_in_queue' using errcode = '42501';
  end if;
  perform public.expire_holds(o.stylist_id);
  select sv.price_ore, b.is_demo into v_price, v_demo
  from public.services sv join public.businesses b on b.id = sv.business_id where sv.id = o.service_id;
  begin
    insert into public.bookings (business_id, service_id, stylist_id, customer_id, starts_at, ends_at, status, source,
                                 price_ore, regular_price_ore, hold_expires_at, is_demo)
    values (o.business_id, o.service_id, o.stylist_id, auth.uid(), o.starts_at, o.ends_at, 'held', 'waitlist',
            v_price, v_price, now() + interval '5 minutes', v_demo)
    returning id into v_booking;
  exception when exclusion_violation then
    raise exception 'slot_taken';
  end;
  update public.waitlist_offers set status = 'held', held_booking_id = v_booking where id = p_offer_id;
  return v_booking;
end;
$$;

create or replace function public.confirm_held_booking(p_booking_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  b record;
  v_auto boolean;
begin
  select bk.*, bz.auto_confirm into b
  from public.bookings bk join public.businesses bz on bz.id = bk.business_id
  where bk.id = p_booking_id for update of bk;
  if b is null or b.customer_id is distinct from auth.uid() then
    raise exception 'not_allowed' using errcode = '42501';
  end if;
  if b.status <> 'held' or b.hold_expires_at < now() then
    raise exception 'hold_expired';
  end if;
  update public.bookings
     set status = case when b.auto_confirm or b.source = 'waitlist' then 'confirmed'::public.booking_status
                       else 'pending'::public.booking_status end,
         hold_expires_at = null
   where id = p_booking_id;
  update public.waitlist_offers set status = 'claimed' where held_booking_id = p_booking_id;
  update public.waitlist_entries set status = 'fulfilled'
   where customer_id = auth.uid() and status = 'active' and service_id = b.service_id
     and (stylist_id is null or stylist_id = b.stylist_id);
end;
$$;

create or replace function public.release_hold(p_booking_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.bookings set status = 'hold_released'
   where id = p_booking_id and customer_id = auth.uid() and status = 'held';
  if not found then
    raise exception 'not_allowed' using errcode = '42501';
  end if;
end;
$$;

-- When a waitlist hold ends without a booking, reopen the offer for the queue.
create or replace function public.on_hold_ended_reopen_offer()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if old.status = 'held' and new.status in ('hold_expired', 'hold_released') and new.source = 'waitlist' then
    update public.waitlist_offers
       set status = case when open_until > now() and starts_at > now() then 'open' else 'released_to_smart_price' end,
           held_booking_id = null
     where held_booking_id = new.id;
  end if;
  return new;
end;
$$;

create trigger bookings_hold_ended_waitlist
  after update of status on public.bookings
  for each row execute function public.on_hold_ended_reopen_offer();

-- pg_cron, every minute: expire holds, hand unclaimed offers to smart pricing, expire old entries.
create or replace function public.waitlist_housekeeping()
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform public.expire_holds();
  update public.waitlist_offers set status = 'released_to_smart_price'
   where status = 'open' and open_until < now();
  update public.waitlist_entries set status = 'expired'
   where status = 'active' and expires_at < now();
end;
$$;

alter table public.waitlist_entries enable row level security;
alter table public.waitlist_offers enable row level security;

create policy "waitlist_entries: customer reads own" on public.waitlist_entries
  for select to authenticated using (customer_id = auth.uid());
create policy "waitlist_entries: customer leaves" on public.waitlist_entries
  for update to authenticated using (customer_id = auth.uid()) with check (customer_id = auth.uid() and status in ('active', 'left'));
create policy "waitlist_entries: salon reads its queue" on public.waitlist_entries
  for select to authenticated using (public.is_business_member(business_id));

create policy "waitlist_offers: salon reads" on public.waitlist_offers
  for select to authenticated using (public.is_business_member(business_id));
create policy "waitlist_offers: matching customers read open" on public.waitlist_offers
  for select to authenticated using (
    status in ('open', 'held') and exists (
      select 1 from public.waitlist_entries e
      where e.customer_id = auth.uid() and public.entry_matches_offer(e, waitlist_offers)
    )
  );
