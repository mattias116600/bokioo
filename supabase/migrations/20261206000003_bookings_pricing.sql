-- Bokioo · 0003 · Bookings, smart pricing and free slots
--
-- Rules enforced here (from the Start här board):
--  * Double bookings are impossible: an exclusion constraint on (stylist, time range).
--  * The app never inserts or updates bookings directly. Every change goes through a
--    function that checks who you are and computes the price on the server.
--  * The floor price of smart pricing never leaves the database. The price function
--    is internal; the app only sees prices of real free slots via get_free_slots().
--  * A price drop never changes an existing booking: the price is stored on the booking.
--  * Bookings at a demo business are always demo bookings.

-- ---------------------------------------------------------------------------
-- Smart pricing rules (business only – never readable by customers)
-- ---------------------------------------------------------------------------
create table public.pricing_rules (
  id                         uuid primary key default gen_random_uuid(),
  business_id                uuid not null references public.businesses (id) on delete cascade,
  service_id                 uuid not null unique references public.services (id) on delete cascade,
  enabled                    boolean not null default true,
  floor_price_ore            int not null check (floor_price_ore >= 0),
  start_hours_before         smallint not null default 24 check (start_hours_before between 1 and 168),
  steps                      smallint not null default 3 check (steps between 1 and 6),
  weekdays                   smallint[] not null default '{1,2,3,4,5}',
  time_from                  time not null default '10:00',
  time_to                    time not null default '15:00',
  max_reduced_per_stylist_day smallint not null default 4 check (max_reduced_per_stylist_day between 0 and 50),
  created_at                 timestamptz not null default now(),
  updated_at                 timestamptz not null default now(),
  foreign key (service_id, business_id) references public.services (id, business_id) on delete cascade
);
create trigger pricing_rules_updated_at before update on public.pricing_rules
  for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------------
-- Bookings
-- ---------------------------------------------------------------------------
create table public.bookings (
  id                  uuid primary key default gen_random_uuid(),
  business_id         uuid not null references public.businesses (id) on delete restrict,
  service_id          uuid not null,
  stylist_id          uuid not null references public.stylist_profiles (id) on delete restrict,
  customer_id         uuid references auth.users (id) on delete set null,
  -- for bookings a salon enters by hand for someone without an account
  customer_name       text,
  customer_phone      text,
  starts_at           timestamptz not null,
  ends_at             timestamptz not null,
  status              public.booking_status not null default 'pending',
  source              public.booking_source not null default 'direct',
  price_ore           int not null check (price_ore >= 0),
  regular_price_ore   int not null check (regular_price_ore >= 0),
  customer_note       text,
  hold_expires_at     timestamptz,
  -- "Ta med en vän": the friend's seat is a held booking linked to the booker's.
  companion_of        uuid references public.bookings (id) on delete set null,
  invite_token        text unique,
  is_demo             boolean not null default false,
  cancelled_at        timestamptz,
  completed_at        timestamptz,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now(),
  foreign key (service_id, business_id) references public.services (id, business_id),
  check (ends_at > starts_at),
  check (status <> 'held' or hold_expires_at is not null),
  check (customer_id is not null or customer_name is not null or status = 'held'),
  constraint bookings_no_overlap exclude using gist (
    stylist_id with =,
    tstzrange(starts_at, ends_at, '[)') with &&
  ) where (status in ('held', 'pending', 'confirmed'))
);
create index bookings_customer_idx on public.bookings (customer_id, starts_at desc);
create index bookings_business_idx on public.bookings (business_id, starts_at);
create index bookings_stylist_idx on public.bookings (stylist_id, starts_at);
create trigger bookings_updated_at before update on public.bookings
  for each row execute function public.set_updated_at();

-- Businesses may read the profiles of customers who booked with them.
create policy "profiles: businesses read their customers" on public.profiles
  for select to authenticated using (
    exists (select 1 from public.bookings b where b.customer_id = profiles.id and public.is_business_member(b.business_id))
  );

-- ---------------------------------------------------------------------------
-- Internal helpers
-- ---------------------------------------------------------------------------

-- Expire holds whose time is up. Safe to call often (pg_cron every minute, and
-- before every booking attempt).
create or replace function public.expire_holds(p_stylist_id uuid default null)
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  n int;
begin
  update public.bookings
     set status = 'hold_expired'
   where status = 'held'
     and hold_expires_at < now()
     and (p_stylist_id is null or stylist_id = p_stylist_id);
  get diagnostics n = row_count;
  return n;
end;
$$;

-- Current price for a slot. INTERNAL: execute is revoked from app roles, so it
-- cannot be probed with made-up times to discover the floor price.
create or replace function public.slot_price(p_service_id uuid, p_stylist_id uuid, p_starts_at timestamptz,
                                             out price_ore int, out regular_price_ore int, out is_reduced boolean)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  s record;
  r record;
  v_tz text;
  v_local timestamp;
  v_lead_hours numeric;
  v_k int;
  v_used int;
  v_price numeric;
begin
  select sv.price_ore, sv.business_id, b.timezone into s
  from public.services sv join public.businesses b on b.id = sv.business_id
  where sv.id = p_service_id;
  regular_price_ore := s.price_ore;
  price_ore := s.price_ore;
  is_reduced := false;

  select * into r from public.pricing_rules where service_id = p_service_id and enabled;
  if r is null or r.floor_price_ore >= s.price_ore then
    return;
  end if;

  v_tz := s.timezone;
  v_local := p_starts_at at time zone v_tz;
  if not (extract(isodow from v_local)::smallint = any (r.weekdays))
     or v_local::time < r.time_from or v_local::time >= r.time_to then
    return;
  end if;

  v_lead_hours := extract(epoch from (p_starts_at - now())) / 3600.0;
  if v_lead_hours <= 0 or v_lead_hours > r.start_hours_before then
    return;
  end if;

  -- Cap how many reduced bookings a stylist gets per day.
  select count(*) into v_used from public.bookings
   where stylist_id = p_stylist_id
     and source = 'smart_price'
     and status in ('held', 'pending', 'confirmed', 'completed')
     and (starts_at at time zone v_tz)::date = v_local::date;
  if v_used >= r.max_reduced_per_stylist_day then
    return;
  end if;

  -- Step k of n as the start time approaches; the last step is the floor.
  v_k := least(r.steps, greatest(1, ceil((1 - v_lead_hours / r.start_hours_before) * r.steps)::int));
  v_price := s.price_ore - (s.price_ore - r.floor_price_ore) * v_k::numeric / r.steps;
  price_ore := greatest(r.floor_price_ore, (round(v_price / 500.0) * 500)::int);  -- round to whole 5 kr
  is_reduced := price_ore < s.price_ore;
end;
$$;

-- Does the stylist work at the salon at that time and perform the service?
create or replace function public.slot_is_bookable(p_service_id uuid, p_stylist_id uuid, p_starts_at timestamptz, p_ends_at timestamptz)
returns boolean
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_business uuid;
  v_tz text;
  v_ls timestamp;
  v_le timestamp;
begin
  select sv.business_id, b.timezone into v_business, v_tz
  from public.services sv join public.businesses b on b.id = sv.business_id
  where sv.id = p_service_id and sv.is_active;
  if v_business is null or not public.stylist_works_at(p_stylist_id, v_business) then
    return false;
  end if;
  if exists (select 1 from public.service_stylists where service_id = p_service_id)
     and not exists (select 1 from public.service_stylists where service_id = p_service_id and stylist_id = p_stylist_id) then
    return false;
  end if;
  v_ls := p_starts_at at time zone v_tz;
  v_le := p_ends_at at time zone v_tz;
  return v_ls::date = v_le::date and exists (
    select 1 from public.working_hours w
    where w.business_id = v_business and w.stylist_id = p_stylist_id
      and w.weekday = extract(isodow from v_ls)
      and w.start_time <= v_ls::time and w.end_time >= v_le::time
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- Public: free slots for a service on a date (15-minute grid)
-- ---------------------------------------------------------------------------
create or replace function public.get_free_slots(p_service_id uuid, p_date date, p_stylist_id uuid default null)
returns table (stylist_id uuid, starts_at timestamptz, ends_at timestamptz,
               price_ore int, regular_price_ore int, is_reduced boolean)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_business uuid;
  v_tz text;
  v_dur int;
begin
  select sv.business_id, b.timezone, sv.duration_min into v_business, v_tz, v_dur
  from public.services sv join public.businesses b on b.id = sv.business_id
  where sv.id = p_service_id and sv.is_active
    and (b.status = 'active' or public.is_business_member(b.id));
  if v_business is null then
    return;
  end if;

  return query
  with stylists as (
    select m.stylist_id from public.staff_memberships m
    where m.business_id = v_business and m.status = 'active'
      and (p_stylist_id is null or m.stylist_id = p_stylist_id)
      and (not exists (select 1 from public.service_stylists ss where ss.service_id = p_service_id)
           or exists (select 1 from public.service_stylists ss where ss.service_id = p_service_id and ss.stylist_id = m.stylist_id))
  ),
  grid as (
    select w.stylist_id,
           (g.t at time zone v_tz) as s_at
    from public.working_hours w
    join stylists st on st.stylist_id = w.stylist_id
    cross join lateral generate_series(p_date + w.start_time, p_date + w.end_time - make_interval(mins => v_dur),
                                       interval '15 minutes') as g(t)
    where w.business_id = v_business and w.weekday = extract(isodow from p_date)
  )
  select g.stylist_id, g.s_at, g.s_at + make_interval(mins => v_dur),
         p.price_ore, p.regular_price_ore, p.is_reduced
  from grid g
  cross join lateral public.slot_price(p_service_id, g.stylist_id, g.s_at) p
  where g.s_at > now()
    and not exists (
      select 1 from public.bookings b
      where b.stylist_id = g.stylist_id
        and tstzrange(b.starts_at, b.ends_at, '[)') && tstzrange(g.s_at, g.s_at + make_interval(mins => v_dur), '[)')
        and (b.status in ('pending', 'confirmed') or (b.status = 'held' and b.hold_expires_at > now()))
    )
  order by g.s_at, g.stylist_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- Customer: create a booking
-- ---------------------------------------------------------------------------
create or replace function public.create_booking(p_service_id uuid, p_stylist_id uuid, p_starts_at timestamptz,
                                                 p_note text default null)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_svc record;
  v_ends timestamptz;
  v_price record;
  v_id uuid;
begin
  if auth.uid() is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;
  select sv.*, b.auto_confirm, b.is_demo as business_is_demo, b.status as business_status into v_svc
  from public.services sv join public.businesses b on b.id = sv.business_id
  where sv.id = p_service_id and sv.is_active;
  if v_svc is null or v_svc.business_status <> 'active' then
    raise exception 'service_not_available';
  end if;
  if p_starts_at <= now() then
    raise exception 'slot_in_past';
  end if;
  v_ends := p_starts_at + make_interval(mins => v_svc.duration_min);
  if not public.slot_is_bookable(p_service_id, p_stylist_id, p_starts_at, v_ends) then
    raise exception 'slot_not_bookable';
  end if;

  perform public.expire_holds(p_stylist_id);
  select * into v_price from public.slot_price(p_service_id, p_stylist_id, p_starts_at);

  begin
    insert into public.bookings (business_id, service_id, stylist_id, customer_id, starts_at, ends_at,
                                 status, source, price_ore, regular_price_ore, customer_note, is_demo)
    values (v_svc.business_id, p_service_id, p_stylist_id, auth.uid(), p_starts_at, v_ends,
            case when v_svc.auto_confirm then 'confirmed'::public.booking_status else 'pending'::public.booking_status end,
            case when v_price.is_reduced then 'smart_price'::public.booking_source else 'direct'::public.booking_source end,
            v_price.price_ore, v_price.regular_price_ore, left(p_note, 500), v_svc.business_is_demo)
    returning id into v_id;
  exception when exclusion_violation then
    raise exception 'slot_taken';
  end;
  return v_id;
end;
$$;

-- "Ta med en vän": book your own seat and hold the friend's seat for 24 h.
-- The friend confirms with their own account via the invite link and pays their own share.
create or replace function public.create_booking_with_friend(p_service_id uuid, p_stylist_id uuid, p_starts_at timestamptz,
                                                             p_friend_service_id uuid, p_friend_stylist_id uuid,
                                                             p_note text default null,
                                                             out booking_id uuid, out friend_invite_token text)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_svc record;
  v_ends timestamptz;
  v_price record;
begin
  booking_id := public.create_booking(p_service_id, p_stylist_id, p_starts_at, p_note);
  select sv.*, b.is_demo as business_is_demo into v_svc
  from public.services sv join public.businesses b on b.id = sv.business_id
  where sv.id = p_friend_service_id and sv.is_active
    and sv.business_id = (select business_id from public.bookings where id = booking_id);
  if v_svc is null then
    raise exception 'friend_service_not_available';
  end if;
  if p_friend_stylist_id = p_stylist_id then
    raise exception 'friend_needs_other_stylist';
  end if;
  v_ends := p_starts_at + make_interval(mins => v_svc.duration_min);
  if not public.slot_is_bookable(p_friend_service_id, p_friend_stylist_id, p_starts_at, v_ends) then
    raise exception 'slot_not_bookable';
  end if;
  select * into v_price from public.slot_price(p_friend_service_id, p_friend_stylist_id, p_starts_at);
  friend_invite_token := encode(extensions.gen_random_bytes(18), 'base64');
  friend_invite_token := translate(friend_invite_token, '+/=', '-_');
  begin
    insert into public.bookings (business_id, service_id, stylist_id, customer_id, starts_at, ends_at, status, source,
                                 price_ore, regular_price_ore, hold_expires_at, companion_of, invite_token, is_demo)
    values (v_svc.business_id, p_friend_service_id, p_friend_stylist_id, null, p_starts_at, v_ends, 'held',
            case when v_price.is_reduced then 'smart_price'::public.booking_source else 'direct'::public.booking_source end,
            v_price.price_ore, v_price.regular_price_ore,
            least(now() + interval '24 hours', p_starts_at - interval '1 hour'), booking_id, friend_invite_token,
            v_svc.business_is_demo);
  exception when exclusion_violation then
    raise exception 'friend_slot_taken';
  end;
end;
$$;

create or replace function public.claim_friend_seat(p_token text)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid;
  v_auto boolean;
begin
  if auth.uid() is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;
  select bk.id, b.auto_confirm into v_id, v_auto
  from public.bookings bk join public.businesses b on b.id = bk.business_id
  where bk.invite_token = p_token and bk.status = 'held' and bk.hold_expires_at > now()
    and bk.customer_id is null
  for update of bk;
  if v_id is null then
    raise exception 'invite_not_valid';
  end if;
  if exists (select 1 from public.bookings c where c.id = (select companion_of from public.bookings where id = v_id)
             and c.customer_id = auth.uid()) then
    raise exception 'cannot_claim_own_friend_seat';
  end if;
  update public.bookings
     set customer_id = auth.uid(),
         status = case when v_auto then 'confirmed'::public.booking_status else 'pending'::public.booking_status end,
         hold_expires_at = null,
         invite_token = null
   where id = v_id;
  return v_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- Status changes
-- ---------------------------------------------------------------------------
create or replace function public.cancel_booking(p_booking_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  b record;
begin
  select * into b from public.bookings where id = p_booking_id for update;
  if b is null then
    raise exception 'not_found';
  end if;
  if b.status not in ('pending', 'confirmed', 'held') then
    raise exception 'not_cancellable';
  end if;
  if b.customer_id = auth.uid() and b.starts_at > now() then
    update public.bookings set status = 'cancelled_by_customer', cancelled_at = now() where id = p_booking_id;
  elsif public.is_business_member(b.business_id) then
    update public.bookings set status = 'cancelled_by_business', cancelled_at = now() where id = p_booking_id;
  else
    raise exception 'not_allowed' using errcode = '42501';
  end if;
  -- Release a friend's held seat together with the main booking.
  update public.bookings set status = 'hold_released'
   where companion_of = p_booking_id and status = 'held';
end;
$$;

create or replace function public.confirm_booking(p_booking_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  b record;
begin
  select * into b from public.bookings where id = p_booking_id for update;
  if b is null or not public.is_business_member(b.business_id) then
    raise exception 'not_allowed' using errcode = '42501';
  end if;
  if b.status <> 'pending' then
    raise exception 'not_pending';
  end if;
  update public.bookings set status = 'confirmed' where id = p_booking_id;
end;
$$;

create or replace function public.complete_booking(p_booking_id uuid, p_no_show boolean default false)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  b record;
begin
  select * into b from public.bookings where id = p_booking_id for update;
  if b is null or not public.is_business_member(b.business_id) then
    raise exception 'not_allowed' using errcode = '42501';
  end if;
  if b.status not in ('pending', 'confirmed') or b.starts_at > now() then
    raise exception 'not_completable';
  end if;
  update public.bookings
     set status = case when p_no_show then 'no_show'::public.booking_status else 'completed'::public.booking_status end,
         completed_at = now()
   where id = p_booking_id;
end;
$$;

-- Salon enters a booking by hand (phone, walk-in). Price is the regular price.
create or replace function public.business_create_booking(p_service_id uuid, p_stylist_id uuid, p_starts_at timestamptz,
                                                          p_customer_name text, p_customer_phone text default null,
                                                          p_customer_id uuid default null)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_svc record;
  v_ends timestamptz;
  v_id uuid;
begin
  select sv.*, b.is_demo as business_is_demo into v_svc
  from public.services sv join public.businesses b on b.id = sv.business_id
  where sv.id = p_service_id;
  if v_svc is null or not public.is_business_member(v_svc.business_id) then
    raise exception 'not_allowed' using errcode = '42501';
  end if;
  v_ends := p_starts_at + make_interval(mins => v_svc.duration_min);
  if not public.stylist_works_at(p_stylist_id, v_svc.business_id) then
    raise exception 'slot_not_bookable';
  end if;
  perform public.expire_holds(p_stylist_id);
  begin
    insert into public.bookings (business_id, service_id, stylist_id, customer_id, customer_name, customer_phone,
                                 starts_at, ends_at, status, source, price_ore, regular_price_ore, is_demo)
    values (v_svc.business_id, p_service_id, p_stylist_id, p_customer_id, p_customer_name, p_customer_phone,
            p_starts_at, v_ends, 'confirmed', 'business', v_svc.price_ore, v_svc.price_ore, v_svc.business_is_demo)
    returning id into v_id;
  exception when exclusion_violation then
    raise exception 'slot_taken';
  end;
  return v_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
alter table public.pricing_rules enable row level security;
alter table public.bookings enable row level security;

-- pricing_rules: only the salon's managers. Customers can never read floor prices.
create policy "pricing_rules: managers all" on public.pricing_rules
  for all to authenticated using (public.is_business_manager(business_id)) with check (public.is_business_manager(business_id));

-- bookings: read only. All writes go through the functions above.
create policy "bookings: customer reads own" on public.bookings
  for select to authenticated using (customer_id = auth.uid());
create policy "bookings: salon reads its bookings" on public.bookings
  for select to authenticated using (public.is_business_member(business_id));
create policy "bookings: stylist reads own" on public.bookings
  for select to authenticated using (public.is_stylist_self(stylist_id));
create policy "bookings: admins read" on public.bookings
  for select to authenticated using (public.is_platform_admin());
