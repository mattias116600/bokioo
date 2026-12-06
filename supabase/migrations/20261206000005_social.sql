-- Bokioo · 0005 · Posts, follows, reviews, Inspo collections, "Vilken ska jag ta?" polls

-- ---------------------------------------------------------------------------
-- Posts (video/image). A post belongs to a salon, a stylist, or both.
-- ---------------------------------------------------------------------------
create table public.posts (
  id            uuid primary key default gen_random_uuid(),
  business_id   uuid references public.businesses (id) on delete cascade,
  stylist_id    uuid references public.stylist_profiles (id) on delete cascade,
  media_type    text not null check (media_type in ('image', 'video')),
  media_url     text not null,
  thumbnail_url text,
  duration_s    smallint,
  caption       text not null default '' check (char_length(caption) <= 2200),
  status        text not null default 'draft' check (status in ('draft', 'scheduled', 'published')),
  hidden_by_admin boolean not null default false,   -- moderation; authors cannot change it
  published_at  timestamptz,
  created_by    uuid references auth.users (id),
  is_demo       boolean not null default false,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  check (business_id is not null or stylist_id is not null)
);
create index posts_feed_idx on public.posts (published_at desc) where status = 'published';
create trigger posts_updated_at before update on public.posts
  for each row execute function public.set_updated_at();

-- "Boka den här looken": the services a post can be booked as.
create table public.post_services (
  post_id    uuid not null references public.posts (id) on delete cascade,
  service_id uuid not null references public.services (id) on delete cascade,
  primary key (post_id, service_id)
);

create or replace function public.can_manage_post(p_business_id uuid, p_stylist_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select (p_business_id is not null and public.is_business_member(p_business_id))
      or (p_stylist_id is not null and public.is_stylist_self(p_stylist_id)
          and (p_business_id is null or public.stylist_works_at(p_stylist_id, p_business_id)));
$$;

-- ---------------------------------------------------------------------------
-- Follows. Who follows whom is private; counts are public via a function.
-- ---------------------------------------------------------------------------
create table public.business_follows (
  user_id            uuid not null references auth.users (id) on delete cascade,
  business_id        uuid not null references public.businesses (id) on delete cascade,
  notify_last_minute boolean not null default false,
  created_at         timestamptz not null default now(),
  primary key (user_id, business_id)
);
create table public.stylist_follows (
  user_id            uuid not null references auth.users (id) on delete cascade,
  stylist_id         uuid not null references public.stylist_profiles (id) on delete cascade,
  -- "Notis när Amira får en lucka" – keeps working when she changes salon.
  notify_free_slots  boolean not null default false,
  created_at         timestamptz not null default now(),
  primary key (user_id, stylist_id)
);

create or replace function public.follower_count(p_business_id uuid default null, p_stylist_id uuid default null)
returns bigint
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when p_business_id is not null then (select count(*) from public.business_follows where business_id = p_business_id)
    else (select count(*) from public.stylist_follows where stylist_id = p_stylist_id)
  end;
$$;

-- ---------------------------------------------------------------------------
-- Reviews – only from a completed booking, one per booking.
-- Reviews attach to the stylist too, so they move with the person.
-- ---------------------------------------------------------------------------
create table public.reviews (
  id                     uuid primary key default gen_random_uuid(),
  booking_id             uuid not null unique references public.bookings (id) on delete cascade,
  customer_id            uuid not null references auth.users (id) on delete cascade,
  business_id            uuid not null references public.businesses (id) on delete cascade,
  stylist_id             uuid not null references public.stylist_profiles (id) on delete cascade,
  rating                 smallint not null check (rating between 1 and 5),
  body                   text not null default '' check (char_length(body) <= 2000),
  reviewer_display_name  text not null,          -- first name + initial, snapshot
  video_url              text,
  -- Two separate consents, both off until the customer actively ticks them.
  consent_show_video     boolean not null default false,
  consent_marketing      boolean not null default false,
  reply_body             text,
  replied_at             timestamptz,
  hidden_by_admin        boolean not null default false,
  is_demo                boolean not null default false,
  created_at             timestamptz not null default now(),
  updated_at             timestamptz not null default now(),
  check (video_url is null or consent_show_video)
);
create index reviews_business_idx on public.reviews (business_id, created_at desc);
create index reviews_stylist_idx on public.reviews (stylist_id, created_at desc);
create trigger reviews_updated_at before update on public.reviews
  for each row execute function public.set_updated_at();

create or replace function public.submit_review(p_booking_id uuid, p_rating smallint, p_body text default '',
                                                p_video_url text default null,
                                                p_consent_show_video boolean default false,
                                                p_consent_marketing boolean default false)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  b record;
  v_name text;
  v_id uuid;
begin
  select * into b from public.bookings where id = p_booking_id;
  if b is null or b.customer_id is distinct from auth.uid() or b.status <> 'completed' then
    raise exception 'only_completed_own_bookings' using errcode = '42501';
  end if;
  if p_video_url is not null and not p_consent_show_video then
    raise exception 'video_needs_consent';
  end if;
  select coalesce(nullif(split_part(display_name, ' ', 1), ''), 'Kund')
         || coalesce(' ' || left(nullif(split_part(display_name, ' ', 2), ''), 1) || '.', '')
    into v_name from public.profiles where id = auth.uid();
  insert into public.reviews (booking_id, customer_id, business_id, stylist_id, rating, body, reviewer_display_name,
                              video_url, consent_show_video, consent_marketing, is_demo)
  values (p_booking_id, auth.uid(), b.business_id, b.stylist_id, p_rating, coalesce(p_body, ''), coalesce(v_name, 'Kund'),
          p_video_url, p_consent_show_video, p_consent_marketing and p_consent_show_video, b.is_demo)
  returning id into v_id;
  return v_id;
end;
$$;

-- The customer can change consent at any time. Withdrawing video consent removes
-- the video link here; an Edge Function deletes the file from Storage.
create or replace function public.update_review_consent(p_review_id uuid, p_show_video boolean, p_marketing boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.reviews
     set consent_show_video = p_show_video,
         consent_marketing = p_marketing and p_show_video,
         video_url = case when p_show_video then video_url end
   where id = p_review_id and customer_id = auth.uid();
  if not found then
    raise exception 'not_allowed' using errcode = '42501';
  end if;
end;
$$;

-- Salons can reply, never edit or delete.
create or replace function public.reply_to_review(p_review_id uuid, p_reply text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_business uuid;
begin
  select business_id into v_business from public.reviews where id = p_review_id;
  if v_business is null or not public.is_business_member(v_business) then
    raise exception 'not_allowed' using errcode = '42501';
  end if;
  update public.reviews set reply_body = left(p_reply, 1000), replied_at = now() where id = p_review_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- Inspo collections (private by default)
-- ---------------------------------------------------------------------------
create table public.collections (
  id         uuid primary key default gen_random_uuid(),
  owner_id   uuid not null references auth.users (id) on delete cascade,
  name       text not null check (char_length(name) between 1 and 60),
  is_private boolean not null default true,
  created_at timestamptz not null default now()
);
create table public.collection_items (
  collection_id uuid not null references public.collections (id) on delete cascade,
  post_id       uuid not null references public.posts (id) on delete cascade,
  created_at    timestamptz not null default now(),
  primary key (collection_id, post_id)
);

-- ---------------------------------------------------------------------------
-- "Vilken ska jag ta?" – friends-only polls that disappear after 48 h
-- ---------------------------------------------------------------------------
create table public.polls (
  id         uuid primary key default gen_random_uuid(),
  owner_id   uuid not null references auth.users (id) on delete cascade,
  question   text not null check (char_length(question) between 1 and 140),
  expires_at timestamptz not null default now() + interval '48 hours',
  created_at timestamptz not null default now(),
  check (expires_at <= created_at + interval '48 hours')
);
create table public.poll_options (
  id         uuid primary key default gen_random_uuid(),
  poll_id    uuid not null references public.polls (id) on delete cascade,
  label      text not null check (char_length(label) between 1 and 60),
  post_id    uuid references public.posts (id) on delete set null,
  image_url  text,
  stylist_id uuid references public.stylist_profiles (id) on delete set null,
  service_id uuid references public.services (id) on delete set null,
  sort_order smallint not null default 0
);
create table public.poll_invites (
  poll_id uuid not null references public.polls (id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  primary key (poll_id, user_id)
);
create table public.poll_votes (
  poll_id   uuid not null references public.polls (id) on delete cascade,
  user_id   uuid not null references auth.users (id) on delete cascade,
  option_id uuid not null references public.poll_options (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (poll_id, user_id)
);

create or replace function public.can_see_poll(p_poll_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.polls p
    where p.id = p_poll_id and p.expires_at > now()
      and (p.owner_id = auth.uid()
           or exists (select 1 from public.poll_invites i where i.poll_id = p.id and i.user_id = auth.uid()))
  );
$$;

create or replace function public.is_poll_owner(p_poll_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.polls where id = p_poll_id and owner_id = auth.uid());
$$;

-- Run from pg_cron: polls are deleted, not just hidden, after they expire.
create or replace function public.delete_expired_polls()
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare n int;
begin
  delete from public.polls where expires_at < now();
  get diagnostics n = row_count;
  return n;
end;
$$;

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
alter table public.posts enable row level security;
alter table public.post_services enable row level security;
alter table public.business_follows enable row level security;
alter table public.stylist_follows enable row level security;
alter table public.reviews enable row level security;
alter table public.collections enable row level security;
alter table public.collection_items enable row level security;
alter table public.polls enable row level security;
alter table public.poll_options enable row level security;
alter table public.poll_invites enable row level security;
alter table public.poll_votes enable row level security;

-- posts
create policy "posts: public read published" on public.posts
  for select to anon, authenticated using (
    status = 'published' and published_at <= now() and not hidden_by_admin
    and (business_id is null or public.business_is_public(business_id))
  );
create policy "posts: authors read own" on public.posts
  for select to authenticated using (public.can_manage_post(business_id, stylist_id));
create policy "posts: authors insert" on public.posts
  for insert to authenticated with check (public.can_manage_post(business_id, stylist_id) and created_by = auth.uid());
create policy "posts: authors update" on public.posts
  for update to authenticated using (public.can_manage_post(business_id, stylist_id))
  with check (public.can_manage_post(business_id, stylist_id));
create policy "posts: authors delete" on public.posts
  for delete to authenticated using (public.can_manage_post(business_id, stylist_id));
create policy "posts: admins moderate" on public.posts
  for all to authenticated using (public.is_platform_admin()) with check (public.is_platform_admin());

create policy "post_services: public read" on public.post_services
  for select to anon, authenticated using (true);
create policy "post_services: authors write" on public.post_services
  for all to authenticated
  using (exists (select 1 from public.posts p where p.id = post_id and public.can_manage_post(p.business_id, p.stylist_id)))
  with check (exists (select 1 from public.posts p where p.id = post_id and public.can_manage_post(p.business_id, p.stylist_id)));

-- follows: own rows only
create policy "business_follows: own" on public.business_follows
  for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "stylist_follows: own" on public.stylist_follows
  for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

-- reviews: public read; customers delete their own; everything else through functions.
create policy "reviews: public read" on public.reviews
  for select to anon, authenticated using (not hidden_by_admin);
create policy "reviews: customer reads own" on public.reviews
  for select to authenticated using (customer_id = auth.uid());
create policy "reviews: customer deletes own" on public.reviews
  for delete to authenticated using (customer_id = auth.uid());
create policy "reviews: admins read" on public.reviews
  for select to authenticated using (public.is_platform_admin());

-- collections
create policy "collections: owner all" on public.collections
  for all to authenticated using (owner_id = auth.uid()) with check (owner_id = auth.uid());
create policy "collections: public read shared" on public.collections
  for select to anon, authenticated using (not is_private);
create policy "collection_items: owner all" on public.collection_items
  for all to authenticated
  using (exists (select 1 from public.collections c where c.id = collection_id and c.owner_id = auth.uid()))
  with check (exists (select 1 from public.collections c where c.id = collection_id and c.owner_id = auth.uid()));
create policy "collection_items: public read shared" on public.collection_items
  for select to anon, authenticated
  using (exists (select 1 from public.collections c where c.id = collection_id and not c.is_private));

-- polls
create policy "polls: owner and invitees read" on public.polls
  for select to authenticated using (owner_id = auth.uid() or public.can_see_poll(id));
create policy "polls: owner create" on public.polls
  for insert to authenticated with check (owner_id = auth.uid());
create policy "polls: owner delete" on public.polls
  for delete to authenticated using (owner_id = auth.uid());
create policy "poll_options: read" on public.poll_options
  for select to authenticated using (public.can_see_poll(poll_id));
create policy "poll_options: owner write" on public.poll_options
  for insert to authenticated with check (public.is_poll_owner(poll_id));
create policy "poll_invites: owner manages" on public.poll_invites
  for all to authenticated using (public.is_poll_owner(poll_id)) with check (public.is_poll_owner(poll_id));
create policy "poll_invites: invitee reads own" on public.poll_invites
  for select to authenticated using (user_id = auth.uid());
create policy "poll_votes: read" on public.poll_votes
  for select to authenticated using (public.can_see_poll(poll_id));
create policy "poll_votes: invitees vote once" on public.poll_votes
  for insert to authenticated with check (
    user_id = auth.uid()
    and public.can_see_poll(poll_id)
    and exists (select 1 from public.poll_invites i where i.poll_id = poll_votes.poll_id and i.user_id = auth.uid())
    and exists (select 1 from public.poll_options o where o.id = option_id and o.poll_id = poll_votes.poll_id)
  );
create policy "poll_votes: change own vote" on public.poll_votes
  for update to authenticated using (user_id = auth.uid() and public.can_see_poll(poll_id))
  with check (user_id = auth.uid() and exists (select 1 from public.poll_options o where o.id = option_id and o.poll_id = poll_votes.poll_id));
