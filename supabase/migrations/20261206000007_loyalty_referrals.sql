-- Bokioo · 0007 · Stammis (stamp cards) and Tipsa & tjäna (referrals)
--
-- Stammis: one stamp card per salon, funded and configured by the salon.
--   A stamp only after a completed visit. Stamps last N months. No streaks.
-- Referrals: credit only after the friend's visit is completed, never at booking.
--   No credit for your own bookings. One first-visit credit per friend per salon.

create table public.loyalty_programs (
  business_id     uuid primary key references public.businesses (id) on delete cascade,
  enabled         boolean not null default true,
  visits_required smallint not null default 6 check (visits_required between 2 and 20),
  reward_text     text not null check (char_length(reward_text) between 3 and 120),
  valid_months    smallint not null default 12 check (valid_months between 3 and 36),
  updated_at      timestamptz not null default now()
);

create table public.loyalty_stamps (
  id          uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses (id) on delete cascade,
  customer_id uuid not null references auth.users (id) on delete cascade,
  booking_id  uuid not null unique references public.bookings (id) on delete cascade,
  expires_at  timestamptz not null,
  redeemed_at timestamptz,
  created_at  timestamptz not null default now()
);
create index loyalty_stamps_card_idx on public.loyalty_stamps (customer_id, business_id) where redeemed_at is null;

create table public.referral_codes (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  code       text not null unique check (code ~ '^[a-z0-9-]{4,30}$'),
  created_at timestamptz not null default now()
);

create table public.referral_attributions (
  referred_user_id uuid primary key references auth.users (id) on delete cascade,
  referrer_id      uuid not null references auth.users (id) on delete cascade,
  created_at       timestamptz not null default now(),
  check (referred_user_id <> referrer_id)
);

create table public.referral_credits (
  id               uuid primary key default gen_random_uuid(),
  referrer_id      uuid not null references auth.users (id) on delete cascade,
  referred_user_id uuid not null references auth.users (id) on delete cascade,
  business_id      uuid not null references public.businesses (id) on delete cascade,
  booking_id       uuid not null unique references public.bookings (id) on delete cascade,
  amount_ore       int not null default 5000,
  status           text not null default 'pending' check (status in ('pending', 'granted', 'void')),
  created_at       timestamptz not null default now(),
  granted_at       timestamptz,
  unique (referred_user_id, business_id)
);

-- Bokioo-saldo: every credit and every use is a row. Balance = sum.
create table public.credit_ledger (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references auth.users (id) on delete cascade,
  amount_ore int not null,
  reason     text not null check (reason in ('referral', 'used_on_booking', 'refund', 'admin_adjustment')),
  ref_id     uuid,
  created_at timestamptz not null default now()
);
create index credit_ledger_user_idx on public.credit_ledger (user_id);

-- Attach the signed-in (new) user to a referrer's code. Only before their first completed visit.
create or replace function public.attribute_referral(p_code text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_referrer uuid;
begin
  select user_id into v_referrer from public.referral_codes where code = lower(p_code);
  if v_referrer is null then
    raise exception 'code_not_found';
  end if;
  if v_referrer = auth.uid() then
    raise exception 'cannot_refer_yourself';
  end if;
  if exists (select 1 from public.bookings where customer_id = auth.uid() and status = 'completed') then
    raise exception 'not_a_new_customer';
  end if;
  insert into public.referral_attributions (referred_user_id, referrer_id) values (auth.uid(), v_referrer)
  on conflict (referred_user_id) do nothing;
end;
$$;

create or replace function public.my_credit_balance()
returns int
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(sum(amount_ore), 0)::int from public.credit_ledger where user_id = auth.uid();
$$;

-- One trigger handles stamps and referral credits as bookings change.
create or replace function public.on_booking_rewards()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  p record;
  a record;
  c record;
begin
  if new.customer_id is null then
    return new;
  end if;

  -- A referred customer's first booking at a salon creates a pending credit for the referrer.
  if tg_op = 'INSERT' or (old.customer_id is null and new.customer_id is not null) then
    select * into a from public.referral_attributions where referred_user_id = new.customer_id;
    if found and a.referrer_id <> new.customer_id then
      insert into public.referral_credits (referrer_id, referred_user_id, business_id, booking_id)
      values (a.referrer_id, new.customer_id, new.business_id, new.id)
      on conflict do nothing;
    end if;
  end if;

  if tg_op = 'UPDATE' and new.status is distinct from old.status then
    if new.status = 'completed' then
      -- Stamp
      select * into p from public.loyalty_programs where business_id = new.business_id and enabled;
      if found then
        insert into public.loyalty_stamps (business_id, customer_id, booking_id, expires_at)
        values (new.business_id, new.customer_id, new.id, now() + make_interval(months => p.valid_months))
        on conflict (booking_id) do nothing;
      end if;
      -- Referral credit granted only now, after the visit.
      update public.referral_credits set status = 'granted', granted_at = now()
       where booking_id = new.id and status = 'pending'
      returning * into c;
      if found then
        insert into public.credit_ledger (user_id, amount_ore, reason, ref_id)
        values (c.referrer_id, c.amount_ore, 'referral', c.id);
      end if;
    elsif new.status in ('cancelled_by_customer', 'cancelled_by_business', 'no_show', 'hold_expired', 'hold_released') then
      -- The friend can still earn the credit on a later booking at the same salon.
      delete from public.referral_credits where booking_id = new.id and status = 'pending';
    end if;
  end if;
  return new;
end;
$$;

create trigger bookings_rewards
  after insert or update on public.bookings
  for each row execute function public.on_booking_rewards();

-- Customer: all my stamp cards.
create or replace function public.my_loyalty_cards()
returns table (business_id uuid, business_name text, stamps int, visits_required int, reward_text text,
               reward_ready boolean, next_expiry timestamptz)
language sql
stable
security definer
set search_path = ''
as $$
  select p.business_id, b.name,
         count(s.id)::int as stamps, p.visits_required, p.reward_text,
         count(s.id) >= p.visits_required as reward_ready,
         min(s.expires_at)
  from public.loyalty_programs p
  join public.businesses b on b.id = p.business_id
  join public.loyalty_stamps s on s.business_id = p.business_id
       and s.customer_id = auth.uid() and s.redeemed_at is null and s.expires_at > now()
  where p.enabled
  group by p.business_id, b.name, p.visits_required, p.reward_text;
$$;

-- Salon: use a customer's reward (marks the oldest stamps as redeemed).
create or replace function public.redeem_loyalty_reward(p_business_id uuid, p_customer_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_req int;
  v_have int;
begin
  if not public.is_business_member(p_business_id) then
    raise exception 'not_allowed' using errcode = '42501';
  end if;
  select visits_required into v_req from public.loyalty_programs where business_id = p_business_id;
  select count(*) into v_have from public.loyalty_stamps
   where business_id = p_business_id and customer_id = p_customer_id and redeemed_at is null and expires_at > now();
  if v_req is null or v_have < v_req then
    raise exception 'reward_not_ready';
  end if;
  update public.loyalty_stamps set redeemed_at = now()
   where id in (select id from public.loyalty_stamps
                where business_id = p_business_id and customer_id = p_customer_id
                  and redeemed_at is null and expires_at > now()
                order by created_at limit v_req);
end;
$$;

alter table public.loyalty_programs enable row level security;
alter table public.loyalty_stamps enable row level security;
alter table public.referral_codes enable row level security;
alter table public.referral_attributions enable row level security;
alter table public.referral_credits enable row level security;
alter table public.credit_ledger enable row level security;

create policy "loyalty_programs: public read enabled" on public.loyalty_programs
  for select to anon, authenticated using (enabled and public.business_is_public(business_id));
create policy "loyalty_programs: managers all" on public.loyalty_programs
  for all to authenticated using (public.is_business_manager(business_id)) with check (public.is_business_manager(business_id));

create policy "loyalty_stamps: customer reads own" on public.loyalty_stamps
  for select to authenticated using (customer_id = auth.uid());
create policy "loyalty_stamps: salon reads" on public.loyalty_stamps
  for select to authenticated using (public.is_business_member(business_id));

create policy "referral_codes: own" on public.referral_codes
  for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

create policy "referral_attributions: referrer or referred reads" on public.referral_attributions
  for select to authenticated using (referrer_id = auth.uid() or referred_user_id = auth.uid());

create policy "referral_credits: referrer reads" on public.referral_credits
  for select to authenticated using (referrer_id = auth.uid());

create policy "credit_ledger: own" on public.credit_ledger
  for select to authenticated using (user_id = auth.uid());
