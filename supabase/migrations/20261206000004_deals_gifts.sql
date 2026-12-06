-- Bokioo · 0004 · Deals (Kupongen) and gift vouchers (Ge bort)
-- Payments themselves (Swish/Klarna/Stripe) are handled by an Edge Function with
-- the service role. The app can only create rows in 'awaiting_payment'; it can
-- never mark anything as paid.

create table public.deals (
  id                 uuid primary key default gen_random_uuid(),
  business_id        uuid not null references public.businesses (id) on delete cascade,
  service_id         uuid references public.services (id) on delete set null,
  title              text not null,
  description        text not null default '',
  terms              text not null default '',
  original_price_ore int not null check (original_price_ore > 0),
  deal_price_ore     int not null check (deal_price_ore > 0),
  quantity           int check (quantity > 0),
  sold_count         int not null default 0 check (sold_count >= 0),
  starts_at          timestamptz not null default now(),
  ends_at            timestamptz not null,
  valid_until        date not null,
  status             text not null default 'draft' check (status in ('draft', 'scheduled', 'active', 'ended')),
  is_demo            boolean not null default false,
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  check (deal_price_ore < original_price_ore),
  check (ends_at > starts_at),
  check (quantity is null or sold_count <= quantity)
);
create index deals_active_idx on public.deals (status, ends_at);
create trigger deals_updated_at before update on public.deals
  for each row execute function public.set_updated_at();

create table public.deal_purchases (
  id                  uuid primary key default gen_random_uuid(),
  deal_id             uuid not null references public.deals (id) on delete restrict,
  buyer_id            uuid not null references auth.users (id) on delete restrict,
  status              text not null default 'awaiting_payment'
                      check (status in ('awaiting_payment', 'paid', 'redeemed', 'refunded', 'cancelled')),
  code                text not null unique default upper(substr(md5(gen_random_uuid()::text), 1, 8)),
  redeemed_booking_id uuid references public.bookings (id),
  price_ore           int not null,
  created_at          timestamptz not null default now(),
  paid_at             timestamptz
);

create table public.gift_vouchers (
  id                  uuid primary key default gen_random_uuid(),
  sender_id           uuid not null references auth.users (id) on delete restrict,
  business_id         uuid not null references public.businesses (id) on delete restrict,
  deal_id             uuid references public.deals (id) on delete restrict,
  amount_ore          int not null check (amount_ore > 0),
  message             text not null default '' check (char_length(message) <= 400),
  recipient_name      text not null,
  recipient_phone     text not null,
  send_at             timestamptz not null default now(),
  valid_until         date not null,
  status              text not null default 'awaiting_payment'
                      check (status in ('awaiting_payment', 'scheduled', 'sent', 'claimed', 'redeemed', 'cancelled', 'expired')),
  claim_code          text not null unique default encode(extensions.gen_random_bytes(12), 'hex'),
  recipient_id        uuid references auth.users (id),
  sent_at             timestamptz,
  claimed_at          timestamptz,
  redeemed_booking_id uuid references public.bookings (id),
  created_at          timestamptz not null default now()
);

-- Start buying a deal. Checks stock; the payment webhook marks it paid and bumps sold_count.
create or replace function public.start_deal_purchase(p_deal_id uuid)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  d record;
  v_id uuid;
begin
  if auth.uid() is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;
  select * into d from public.deals where id = p_deal_id for update;
  if d is null or d.status <> 'active' or now() not between d.starts_at and d.ends_at
     or not public.business_is_public(d.business_id) then
    raise exception 'deal_not_available';
  end if;
  if d.quantity is not null and d.sold_count >= d.quantity then
    raise exception 'deal_sold_out';
  end if;
  insert into public.deal_purchases (deal_id, buyer_id, price_ore) values (p_deal_id, auth.uid(), d.deal_price_ore)
  returning id into v_id;
  return v_id;
end;
$$;

-- Gift: the price comes from the deal (or the amount for an open value voucher), never from the app.
create or replace function public.create_gift_voucher(p_business_id uuid, p_deal_id uuid, p_amount_ore int,
                                                      p_recipient_name text, p_recipient_phone text,
                                                      p_message text default '', p_send_at timestamptz default now())
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  d record;
  v_amount int;
  v_valid date;
  v_id uuid;
begin
  if auth.uid() is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;
  if not public.business_is_public(p_business_id) then
    raise exception 'business_not_available';
  end if;
  if p_deal_id is not null then
    select * into d from public.deals where id = p_deal_id and business_id = p_business_id and status = 'active';
    if d is null then
      raise exception 'deal_not_available';
    end if;
    v_amount := d.deal_price_ore;
    v_valid := d.valid_until;
  else
    if p_amount_ore is null or p_amount_ore < 10000 or p_amount_ore > 1000000 then  -- 100–10 000 kr
      raise exception 'invalid_amount';
    end if;
    v_amount := p_amount_ore;
    v_valid := (now() + interval '12 months')::date;
  end if;
  insert into public.gift_vouchers (sender_id, business_id, deal_id, amount_ore, message, recipient_name,
                                    recipient_phone, send_at, valid_until)
  values (auth.uid(), p_business_id, p_deal_id, v_amount, coalesce(p_message, ''), p_recipient_name,
          p_recipient_phone, greatest(p_send_at, now()), v_valid)
  returning id into v_id;
  return v_id;
end;
$$;

-- The sender can cancel until the SMS has been sent.
create or replace function public.cancel_gift_voucher(p_voucher_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.gift_vouchers set status = 'cancelled'
   where id = p_voucher_id and sender_id = auth.uid() and status in ('awaiting_payment', 'scheduled') and sent_at is null;
  if not found then
    raise exception 'not_cancellable';
  end if;
  -- Refunds for paid vouchers are triggered by the payment Edge Function listening for this change.
end;
$$;

create or replace function public.claim_gift_voucher(p_code text)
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
  update public.gift_vouchers
     set recipient_id = auth.uid(), status = 'claimed', claimed_at = now()
   where claim_code = p_code and status = 'sent' and valid_until >= current_date and recipient_id is null
  returning id into v_id;
  if v_id is null then
    raise exception 'code_not_valid';
  end if;
  return v_id;
end;
$$;

alter table public.deals enable row level security;
alter table public.deal_purchases enable row level security;
alter table public.gift_vouchers enable row level security;

create policy "deals: public read live" on public.deals
  for select to anon, authenticated using (status in ('active', 'scheduled') and public.business_is_public(business_id));
create policy "deals: members read" on public.deals
  for select to authenticated using (public.is_business_member(business_id));
create policy "deals: managers write" on public.deals
  for all to authenticated using (public.is_business_manager(business_id)) with check (public.is_business_manager(business_id));

create policy "deal_purchases: buyer reads own" on public.deal_purchases
  for select to authenticated using (buyer_id = auth.uid());
create policy "deal_purchases: salon reads" on public.deal_purchases
  for select to authenticated using (exists (select 1 from public.deals d where d.id = deal_id and public.is_business_member(d.business_id)));

create policy "gift_vouchers: sender reads own" on public.gift_vouchers
  for select to authenticated using (sender_id = auth.uid());
create policy "gift_vouchers: recipient reads claimed" on public.gift_vouchers
  for select to authenticated using (recipient_id = auth.uid());
