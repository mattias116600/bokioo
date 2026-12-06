-- Bokioo · security and booking tests
-- Runs on plain PostgreSQL after 00_supabase_stub.sql and all migrations.
-- Every check raises 'TEST FAILED: …' if the database lets something through that
-- it must not, or blocks something it must allow.
\set ON_ERROR_STOP 1

-- ---------------------------------------------------------------------------
-- Fixtures (as superuser = service role)
-- ---------------------------------------------------------------------------
insert into auth.users (id, email, raw_user_meta_data) values
  ('11111111-1111-1111-1111-111111111111', 'elin@test.se',    '{"display_name":"Elin Berg"}'),
  ('22222222-2222-2222-2222-222222222222', 'amira@test.se',   '{"display_name":"Amira Haddad"}'),
  ('33333333-3333-3333-3333-333333333333', 'lina@test.se',    '{"display_name":"Lina Karlsson"}'),
  ('44444444-4444-4444-4444-444444444444', 'sara@test.se',    '{"display_name":"Sara Lind"}'),
  ('55555555-5555-5555-5555-555555555555', 'admin@test.se',   '{"display_name":"Admin"}'),
  ('66666666-6666-6666-6666-666666666666', 'outsider@test.se','{"display_name":"Ute Sider"}');
insert into public.platform_admins (user_id) values ('55555555-5555-5555-5555-555555555555');

create or replace function pg_temp.as_user(p uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', coalesce(p::text, ''), true);
  if p is null then execute 'set local role anon'; else execute 'set local role authenticated'; end if;
end $$;
create or replace function pg_temp.expect_error(p_sql text, p_like text) returns void language plpgsql as $$
begin
  begin
    execute p_sql;
  exception when others then
    if sqlerrm like p_like then return; end if;
    raise exception 'TEST FAILED: expected error like "%" from: %  — got: %', p_like, p_sql, sqlerrm;
  end;
  raise exception 'TEST FAILED: expected error like "%" but it succeeded: %', p_like, p_sql;
end $$;
create or replace function pg_temp.check(p_ok boolean, p_msg text) returns void language plpgsql as $$
begin
  if not coalesce(p_ok, false) then raise exception 'TEST FAILED: %', p_msg; end if;
  raise notice 'ok – %', p_msg;
end $$;
grant execute on all functions in schema pg_temp to anon, authenticated;

-- Owner creates the business (lands in pending_review), admin approves it.
begin;
select pg_temp.as_user('11111111-1111-1111-1111-111111111111');
select public.create_business('Studio Nordic', 'studio-nordic') as business_id \gset
commit;

begin;
select pg_temp.as_user('11111111-1111-1111-1111-111111111111');
select pg_temp.expect_error($$select public.admin_set_business_status('$$ || :'business_id' || $$', 'active', 'själv')$$, '%not_allowed%');
select pg_temp.expect_error($$update public.businesses set status = 'active' where id = '$$ || :'business_id' || $$'$$, '%permission denied%');
rollback;

begin;
select pg_temp.as_user(null);
select pg_temp.check((select count(*) from public.businesses) = 0, 'anon cannot see a business pending review');
rollback;

begin;
select pg_temp.as_user('55555555-5555-5555-5555-555555555555');
select public.admin_set_business_status(:'business_id', 'active', 'Granskad: org.nr och adress ok');
commit;

-- Stylist Amira owns her profile; the salon invites her; she accepts.
begin;
select pg_temp.as_user('22222222-2222-2222-2222-222222222222');
insert into public.stylist_profiles (user_id, slug, display_name, title)
values (auth.uid(), 'amira-haddad', 'Amira Haddad', 'Frisör') returning id as amira_id \gset
commit;

begin;
select pg_temp.as_user('11111111-1111-1111-1111-111111111111');
insert into public.stylist_profiles (managed_by_business, slug, display_name, title)
values (:'business_id', 'jonas-lind', 'Jonas Lind', 'Barberare') returning id as jonas_id \gset
select public.invite_stylist(:'business_id', :'amira_id') as membership_id \gset
select public.invite_stylist(:'business_id', :'jonas_id');
insert into public.services (business_id, name, duration_min, price_ore, rebook_interval_weeks)
values (:'business_id', 'Damklippning', 45, 65000, 6) returning id as svc_id \gset
insert into public.services (business_id, name, duration_min, price_ore)
values (:'business_id', 'Herrklippning', 30, 45000) returning id as herr_id \gset
insert into public.working_hours (business_id, stylist_id, weekday, start_time, end_time)
select :'business_id'::uuid, s, d, '00:00', '23:59'
from unnest(array[:'amira_id'::uuid, :'jonas_id'::uuid]) s, generate_series(1, 7) d;
insert into public.loyalty_programs (business_id, visits_required, reward_text) values (:'business_id', 2, '20 % på valfri tjänst');
commit;

begin;
select pg_temp.as_user('66666666-6666-6666-6666-666666666666');
select pg_temp.expect_error($$select public.respond_to_membership('$$ || :'membership_id' || $$', true)$$, '%not_allowed%');
rollback;

begin;
select pg_temp.as_user('22222222-2222-2222-2222-222222222222');
select public.respond_to_membership(:'membership_id', true);
commit;

-- A slot tomorrow 10:00 Stockholm time
select (((now() at time zone 'Europe/Stockholm')::date + 1) + time '10:00') at time zone 'Europe/Stockholm' as t1 \gset

-- ---------------------------------------------------------------------------
-- 1. Free slots and double-booking protection
-- ---------------------------------------------------------------------------
begin;
select pg_temp.as_user(null);
select pg_temp.check((select count(*) from public.get_free_slots(:'svc_id', ((now() at time zone 'Europe/Stockholm')::date + 1), :'amira_id')) > 0,
                     'anon sees free slots for an active salon');
select pg_temp.expect_error($$select * from public.pricing_rules$$, '%permission denied%');
select pg_temp.expect_error($$select public.slot_price('$$ || :'svc_id' || $$', '$$ || :'amira_id' || $$', now() + interval '1 hour')$$, '%permission denied%');
rollback;

begin;
select pg_temp.as_user('33333333-3333-3333-3333-333333333333');
select public.create_booking(:'svc_id', :'amira_id', :'t1', 'Första gången') as lina_booking \gset
commit;

begin;
select pg_temp.as_user('44444444-4444-4444-4444-444444444444');
select pg_temp.expect_error($$select public.create_booking('$$ || :'svc_id' || $$', '$$ || :'amira_id' || $$', '$$ || :'t1' || $$')$$, '%slot_taken%');
select pg_temp.expect_error($$select public.create_booking('$$ || :'svc_id' || $$', '$$ || :'amira_id' || $$', '$$ || :'t1' || $$'::timestamptz + interval '30 minutes')$$, '%slot_taken%');
select pg_temp.expect_error($$insert into public.bookings (business_id, service_id, stylist_id, customer_id, starts_at, ends_at, price_ore, regular_price_ore)
  values ('$$ || :'business_id' || $$', '$$ || :'svc_id' || $$', '$$ || :'amira_id' || $$', auth.uid(), now() + interval '3 days', now() + interval '3 days 1 hour', 0, 0)$$, '%permission denied%');
select pg_temp.check((select count(*) from public.bookings) = 0, 'Sara cannot see Lina''s booking');
select pg_temp.check(not exists (select 1 from public.get_free_slots(:'svc_id', ((now() at time zone 'Europe/Stockholm')::date + 1), :'amira_id') where starts_at = :'t1'),
                     'booked slot no longer offered');
rollback;

begin;
select pg_temp.as_user('33333333-3333-3333-3333-333333333333');
select pg_temp.check((select price_ore from public.bookings where id = :'lina_booking') = 65000, 'price stored on the booking');
select pg_temp.expect_error($$update public.bookings set price_ore = 1 where id = '$$ || :'lina_booking' || $$'$$, '%permission denied%');
rollback;

begin;
select pg_temp.as_user('11111111-1111-1111-1111-111111111111');
select pg_temp.check((select count(*) from public.bookings where business_id = :'business_id') = 1, 'salon sees its booking');
select pg_temp.check((select display_name from public.profiles where id = '33333333-3333-3333-3333-333333333333') = 'Lina Karlsson',
                     'salon can read its customer''s profile');
select pg_temp.check((select count(*) from public.profiles where id = '44444444-4444-4444-4444-444444444444') = 0,
                     'salon cannot read profiles of people who never booked there');
rollback;

-- ---------------------------------------------------------------------------
-- 2. Waitlist: cancel -> offer -> first tap holds -> confirm
-- ---------------------------------------------------------------------------
begin;
select pg_temp.as_user('44444444-4444-4444-4444-444444444444');
select public.join_waitlist(:'svc_id', :'amira_id');
commit;

begin;
select pg_temp.as_user('33333333-3333-3333-3333-333333333333');
select public.cancel_booking(:'lina_booking');
commit;

select id as offer_id from public.waitlist_offers where source_booking_id = :'lina_booking' \gset
select pg_temp.check(:'offer_id' is not null, 'cancellation created a waitlist offer');

begin;
select pg_temp.as_user('66666666-6666-6666-6666-666666666666');
select pg_temp.expect_error($$select public.claim_waitlist_offer('$$ || :'offer_id' || $$')$$, '%not_in_queue%');
rollback;

begin;
select pg_temp.as_user('44444444-4444-4444-4444-444444444444');
select public.claim_waitlist_offer(:'offer_id') as sara_hold \gset
select pg_temp.check((select status::text from public.bookings where id = :'sara_hold') = 'held', 'first tap gets a hold');
commit;

begin;
select pg_temp.as_user('33333333-3333-3333-3333-333333333333');
select pg_temp.expect_error($$select public.create_booking('$$ || :'svc_id' || $$', '$$ || :'amira_id' || $$', '$$ || :'t1' || $$')$$, '%slot_taken%');
rollback;

begin;
select pg_temp.as_user('44444444-4444-4444-4444-444444444444');
select public.confirm_held_booking(:'sara_hold');
select pg_temp.check((select status::text from public.bookings where id = :'sara_hold') = 'confirmed', 'hold confirmed into a booking');
commit;

begin;
update public.bookings set status = 'cancelled_by_business' where id = :'sara_hold';
commit;
-- (no one else in the queue now: Sara's entry was fulfilled, so no new offer)
select pg_temp.check((select count(*) from public.waitlist_offers where source_booking_id = :'sara_hold') = 0,
                     'no offer when the queue is empty');

-- ---------------------------------------------------------------------------
-- 3. Smart pricing: floor never exceeded downward, price stored, never readable
-- ---------------------------------------------------------------------------
insert into public.pricing_rules (business_id, service_id, floor_price_ore, start_hours_before, steps, weekdays, time_from, time_to)
values (:'business_id', :'svc_id', 49500, 24, 3, '{1,2,3,4,5,6,7}', '00:00', '23:59');
select pg_temp.check((select price_ore from public.slot_price(:'svc_id', :'amira_id', now() + interval '1 hour')) = 49500, 'last step is the floor');
select pg_temp.check((select price_ore from public.slot_price(:'svc_id', :'amira_id', now() + interval '20 hours')) between 49500 and 65000
                      and (select is_reduced from public.slot_price(:'svc_id', :'amira_id', now() + interval '20 hours')), 'first step is reduced');
select pg_temp.check((select price_ore from public.slot_price(:'svc_id', :'amira_id', now() + interval '30 hours')) = 65000, 'regular price outside window');
begin;
select pg_temp.as_user('33333333-3333-3333-3333-333333333333');
select pg_temp.check((select count(*) from public.pricing_rules) = 0, 'customers cannot read pricing rules');
rollback;

-- ---------------------------------------------------------------------------
-- 4. Reviews only from completed visits; salon replies but cannot edit
-- ---------------------------------------------------------------------------
-- A past visit (inserted as service role, as the history import would)
insert into public.bookings (id, business_id, service_id, stylist_id, customer_id, starts_at, ends_at, status, price_ore, regular_price_ore)
values ('bbbbbbbb-0000-0000-0000-000000000001', :'business_id', :'svc_id', :'amira_id', '33333333-3333-3333-3333-333333333333',
        now() - interval '3 days', now() - interval '3 days' + interval '45 minutes', 'confirmed', 65000, 65000);

begin;
select pg_temp.as_user('33333333-3333-3333-3333-333333333333');
select pg_temp.expect_error($$select public.submit_review('bbbbbbbb-0000-0000-0000-000000000001', 5::smallint, 'Bra')$$, '%only_completed_own_bookings%');
rollback;

begin;
select pg_temp.as_user('11111111-1111-1111-1111-111111111111');
select public.complete_booking('bbbbbbbb-0000-0000-0000-000000000001');
commit;

begin;
select pg_temp.as_user('44444444-4444-4444-4444-444444444444');
select pg_temp.expect_error($$select public.submit_review('bbbbbbbb-0000-0000-0000-000000000001', 1::smallint, 'Fake')$$, '%only_completed_own_bookings%');
rollback;

begin;
select pg_temp.as_user('33333333-3333-3333-3333-333333333333');
select pg_temp.expect_error($$select public.submit_review('bbbbbbbb-0000-0000-0000-000000000001', 5::smallint, 'x', 'https://v.mp4', false, false)$$, '%video_needs_consent%');
select public.submit_review('bbbbbbbb-0000-0000-0000-000000000001', 5::smallint, 'Äntligen en bob som håller formen.') as review_id \gset
select pg_temp.expect_error($$select public.submit_review('bbbbbbbb-0000-0000-0000-000000000001', 4::smallint, 'igen')$$, '%duplicate key%');
commit;

begin;
select pg_temp.as_user('11111111-1111-1111-1111-111111111111');
select public.reply_to_review(:'review_id', 'Tack Lina!');
select pg_temp.expect_error($$update public.reviews set body = 'ändrat' where id = '$$ || :'review_id' || $$'$$, '%permission denied%');
delete from public.reviews where id = :'review_id';   -- RLS: removes nothing for the salon
commit;
select pg_temp.check((select count(*) from public.reviews where id = :'review_id') = 1, 'salon cannot delete a review');
select pg_temp.check((select reviewer_display_name from public.reviews where id = :'review_id') = 'Lina K.', 'reviewer shown as first name + initial');

-- Loyalty stamp was created by the completed visit
select pg_temp.check((select count(*) from public.loyalty_stamps where booking_id = 'bbbbbbbb-0000-0000-0000-000000000001') = 1, 'completed visit gives a stamp');

-- ---------------------------------------------------------------------------
-- 5. Referrals: credit only after the friend's visit
-- ---------------------------------------------------------------------------
begin;
select pg_temp.as_user('33333333-3333-3333-3333-333333333333');
insert into public.referral_codes (user_id, code) values (auth.uid(), 'lina-k');
select pg_temp.expect_error($$select public.attribute_referral('lina-k')$$, '%cannot_refer_yourself%');
commit;

begin;
select pg_temp.as_user('66666666-6666-6666-6666-666666666666');
select public.attribute_referral('lina-k');
select public.create_booking(:'svc_id', :'amira_id', :'t1'::timestamptz + interval '2 hours') as ref_booking \gset
commit;
select pg_temp.check((select status from public.referral_credits where booking_id = :'ref_booking') = 'pending', 'credit pending at booking');
begin;
select pg_temp.as_user('33333333-3333-3333-3333-333333333333');
select pg_temp.check(public.my_credit_balance() = 0, 'no credit before the visit');
rollback;
update public.bookings set starts_at = now() - interval '2 hours', ends_at = now() - interval '75 minutes' where id = :'ref_booking';
begin;
select pg_temp.as_user('11111111-1111-1111-1111-111111111111');
select public.complete_booking(:'ref_booking');
commit;
begin;
select pg_temp.as_user('33333333-3333-3333-3333-333333333333');
select pg_temp.check(public.my_credit_balance() = 5000, 'credit granted after the completed visit');
rollback;

-- ---------------------------------------------------------------------------
-- 6. Book with a friend
-- ---------------------------------------------------------------------------
begin;
select pg_temp.as_user('33333333-3333-3333-3333-333333333333');
select booking_id as fb, friend_invite_token as tok
from public.create_booking_with_friend(:'svc_id', :'amira_id', :'t1'::timestamptz + interval '1 day', :'herr_id', :'jonas_id') \gset
select pg_temp.expect_error($$select public.claim_friend_seat('$$ || :'tok' || $$')$$, '%cannot_claim_own_friend_seat%');
commit;
begin;
select pg_temp.as_user('44444444-4444-4444-4444-444444444444');
select public.claim_friend_seat(:'tok') as friend_booking \gset
select pg_temp.check((select customer_id from public.bookings where id = :'friend_booking') = auth.uid(), 'friend claims own seat');
commit;

-- ---------------------------------------------------------------------------
-- 7. Admin: audit log is append-only; outsiders see no admin data
-- ---------------------------------------------------------------------------
select pg_temp.check((select count(*) from public.admin_audit_log) = 1, 'approval was logged');
select pg_temp.expect_error($$delete from public.admin_audit_log$$, '%append-only%');
select pg_temp.expect_error($$update public.admin_audit_log set reason = 'x'$$, '%append-only%');
begin;
select pg_temp.as_user('11111111-1111-1111-1111-111111111111');
select pg_temp.check((select count(*) from public.admin_audit_log) = 0, 'non-admins cannot read the audit log');
select pg_temp.check((select count(*) from public.platform_admins) = 0, 'non-admins cannot list admins');
select pg_temp.expect_error($$insert into public.platform_admins values (auth.uid())$$, '%permission denied%');
rollback;

-- ---------------------------------------------------------------------------
-- 8. Polls: invite-only
-- ---------------------------------------------------------------------------
begin;
select pg_temp.as_user('33333333-3333-3333-3333-333333333333');
insert into public.polls (owner_id, question) values (auth.uid(), 'Våga korta?') returning id as poll_id \gset
insert into public.poll_options (poll_id, label) values (:'poll_id', 'Bob') returning id as opt_id \gset
insert into public.poll_invites (poll_id, user_id) values (:'poll_id', '44444444-4444-4444-4444-444444444444');
commit;
begin;
select pg_temp.as_user('66666666-6666-6666-6666-666666666666');
select pg_temp.check((select count(*) from public.polls) = 0, 'uninvited user cannot see the poll');
select pg_temp.expect_error($$insert into public.poll_votes (poll_id, user_id, option_id) values ('$$ || :'poll_id' || $$', auth.uid(), '$$ || :'opt_id' || $$')$$, '%row-level security%');
rollback;
begin;
select pg_temp.as_user('44444444-4444-4444-4444-444444444444');
insert into public.poll_votes (poll_id, user_id, option_id) values (:'poll_id', auth.uid(), :'opt_id');
select pg_temp.check((select count(*) from public.poll_votes) = 1, 'invited friend votes');
commit;

-- ---------------------------------------------------------------------------
-- 9. Storage: uploads only into your own folders
-- ---------------------------------------------------------------------------
begin;
select pg_temp.as_user('11111111-1111-1111-1111-111111111111');
insert into storage.objects (bucket_id, name) values ('media', 'business/' || :'business_id' || '/cover.jpg');
select pg_temp.check(true, 'salon member uploads into the salon folder');
select pg_temp.expect_error($$insert into storage.objects (bucket_id, name) values ('media', 'business/00000000-0000-0000-0000-000000000000/x.jpg')$$, '%row-level security%');
select pg_temp.expect_error($$insert into storage.objects (bucket_id, name) values ('media', 'business/not-a-uuid/x.jpg')$$, '%row-level security%');
insert into storage.objects (bucket_id, name) values ('media', 'stylist/' || :'jonas_id' || '/klipp.jpg');
select pg_temp.check(true, 'salon manager uploads for a stylist profile it manages');
commit;
begin;
select pg_temp.as_user('66666666-6666-6666-6666-666666666666');
select pg_temp.expect_error($$insert into storage.objects (bucket_id, name) values ('media', 'business/$$ || :'business_id' || $$/hack.jpg')$$, '%row-level security%');
select pg_temp.expect_error($$insert into storage.objects (bucket_id, name) values ('media', 'stylist/$$ || :'amira_id' || $$/hack.jpg')$$, '%row-level security%');
insert into storage.objects (bucket_id, name) values ('avatars', auth.uid()::text || '/me.jpg');
select pg_temp.check(true, 'user uploads own avatar');
select pg_temp.expect_error($$insert into storage.objects (bucket_id, name) values ('avatars', '33333333-3333-3333-3333-333333333333/fake.jpg')$$, '%row-level security%');
select pg_temp.check((select count(*) from storage.objects where bucket_id = 'media') = 0, 'outsider cannot list salon files');
commit;
begin;
select pg_temp.as_user('22222222-2222-2222-2222-222222222222');
insert into storage.objects (bucket_id, name) values ('media', 'stylist/' || :'amira_id' || '/bob.jpg');
select pg_temp.check(true, 'stylist uploads into her own folder');
commit;

select 'ALL TESTS PASSED' as result;
