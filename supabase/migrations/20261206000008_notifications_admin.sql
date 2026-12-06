-- Bokioo · 0008 · Notifications, admin actions with an append-only audit log, search queries, scheduled jobs

create table public.notifications (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references auth.users (id) on delete cascade,
  type       text not null check (type in ('booking', 'waitlist_offer', 'last_minute', 'deal', 'review', 'weekly_digest',
                                            'membership', 'gift', 'referral', 'poll', 'system')),
  title      text not null,
  body       text not null default '',
  data       jsonb not null default '{}',
  read_at    timestamptz,
  created_at timestamptz not null default now()
);
create index notifications_user_idx on public.notifications (user_id, created_at desc);

-- ---------------------------------------------------------------------------
-- Audit log – append only. No role can update or delete rows, the service role included.
-- ---------------------------------------------------------------------------
create table public.admin_audit_log (
  id           bigint generated always as identity primary key,
  actor_id     uuid references auth.users (id) on delete set null,
  action       text not null,
  target_table text not null,
  target_id    uuid,
  reason       text,
  details      jsonb not null default '{}',
  created_at   timestamptz not null default now()
);

create or replace function public.audit_log_is_append_only()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'admin_audit_log is append-only';
end;
$$;
create trigger admin_audit_log_no_update before update or delete on public.admin_audit_log
  for each row execute function public.audit_log_is_append_only();
create trigger admin_audit_log_no_truncate before truncate on public.admin_audit_log
  for each statement execute function public.audit_log_is_append_only();

create or replace function public.write_audit(p_action text, p_table text, p_target uuid, p_reason text, p_details jsonb default '{}')
returns void
language sql
security definer
set search_path = ''
as $$
  insert into public.admin_audit_log (actor_id, action, target_table, target_id, reason, details)
  values (auth.uid(), p_action, p_table, p_target, p_reason, coalesce(p_details, '{}'));
$$;

-- ---------------------------------------------------------------------------
-- Admin actions. The admin UI is hidden for others, but the real check is here.
-- ---------------------------------------------------------------------------
create or replace function public.admin_set_business_status(p_business_id uuid, p_status public.business_status, p_reason text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_old public.business_status;
begin
  if not public.is_platform_admin() then
    raise exception 'not_allowed' using errcode = '42501';
  end if;
  if coalesce(trim(p_reason), '') = '' then
    raise exception 'reason_required';
  end if;
  select status into v_old from public.businesses where id = p_business_id for update;
  if v_old is null then
    raise exception 'not_found';
  end if;
  update public.businesses set status = p_status where id = p_business_id;
  perform public.write_audit('business.set_status', 'businesses', p_business_id, p_reason,
                             jsonb_build_object('from', v_old, 'to', p_status));
end;
$$;

create or replace function public.admin_moderate(p_table text, p_id uuid, p_hidden boolean, p_reason text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_platform_admin() then
    raise exception 'not_allowed' using errcode = '42501';
  end if;
  if coalesce(trim(p_reason), '') = '' then
    raise exception 'reason_required';
  end if;
  if p_table = 'posts' then
    update public.posts set hidden_by_admin = p_hidden where id = p_id;
  elsif p_table = 'reviews' then
    update public.reviews set hidden_by_admin = p_hidden where id = p_id;
  else
    raise exception 'unsupported_table';
  end if;
  if not found then
    raise exception 'not_found';
  end if;
  perform public.write_audit(case when p_hidden then 'moderation.hide' else 'moderation.restore' end,
                             p_table, p_id, p_reason);
end;
$$;

-- ---------------------------------------------------------------------------
-- Search queries (for improving search). Kept 90 days, readable only by admins.
-- ---------------------------------------------------------------------------
create table public.search_queries (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid references auth.users (id) on delete set null,
  query      text not null check (char_length(query) <= 200),
  filters    jsonb not null default '{}',
  city       text,
  created_at timestamptz not null default now()
);

create or replace function public.purge_old_search_queries()
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare n int;
begin
  delete from public.search_queries where created_at < now() - interval '90 days';
  get diagnostics n = row_count;
  return n;
end;
$$;

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
alter table public.notifications enable row level security;
alter table public.admin_audit_log enable row level security;
alter table public.search_queries enable row level security;

create policy "notifications: own read" on public.notifications
  for select to authenticated using (user_id = auth.uid());
create policy "notifications: own mark read" on public.notifications
  for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "notifications: own delete" on public.notifications
  for delete to authenticated using (user_id = auth.uid());

create policy "admin_audit_log: admins read" on public.admin_audit_log
  for select to authenticated using (public.is_platform_admin());

create policy "search_queries: insert own" on public.search_queries
  for insert to anon, authenticated with check (user_id is null or user_id = auth.uid());
create policy "search_queries: admins read" on public.search_queries
  for select to authenticated using (public.is_platform_admin());

-- ---------------------------------------------------------------------------
-- Scheduled jobs (pg_cron is available on Supabase; skipped where it is missing)
-- ---------------------------------------------------------------------------
do $$
begin
  if exists (select 1 from pg_available_extensions where name = 'pg_cron') then
    create extension if not exists pg_cron;
    perform cron.schedule('bokioo-waitlist-housekeeping', '* * * * *', 'select public.waitlist_housekeeping()');
    perform cron.schedule('bokioo-delete-expired-polls', '*/15 * * * *', 'select public.delete_expired_polls()');
    perform cron.schedule('bokioo-purge-search-queries', '17 3 * * *', 'select public.purge_old_search_queries()');
  else
    raise notice 'pg_cron not available – schedule the jobs manually';
  end if;
end;
$$;
