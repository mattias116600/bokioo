-- Bokioo · 0009 · Privileges
--
-- RLS decides WHICH ROWS a user may touch. These grants decide WHICH TABLES,
-- COLUMNS and FUNCTIONS the app roles (anon = not signed in, authenticated =
-- signed in) may use at all. Least privilege: start from nothing, grant what the
-- app needs. Columns like status, is_demo, sold_count and hidden_by_admin are
-- never writable from the app; they change only through checked functions.

-- ---------------------------------------------------------------------------
-- Start from zero
-- ---------------------------------------------------------------------------
revoke all on all tables in schema public from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;
revoke execute on all functions in schema public from public, anon, authenticated;

grant usage on schema public to anon, authenticated;
grant all on all tables in schema public to service_role;
grant all on all sequences in schema public to service_role;
grant execute on all functions in schema public to service_role;

-- ---------------------------------------------------------------------------
-- Read access (RLS still filters rows)
-- ---------------------------------------------------------------------------
grant select on
  public.categories, public.businesses, public.stylist_profiles, public.staff_memberships,
  public.services, public.service_stylists, public.working_hours, public.deals,
  public.posts, public.post_services, public.reviews, public.collections, public.collection_items,
  public.loyalty_programs
to anon;

grant select on all tables in schema public to authenticated;

-- ---------------------------------------------------------------------------
-- Write access, column by column where it matters
-- ---------------------------------------------------------------------------
grant update (display_name, avatar_url, phone, city, marketing_opt_in) on public.profiles to authenticated;

grant insert, update, delete on public.notification_preferences to authenticated;

grant insert, update, delete on public.categories to authenticated;          -- admins only, by RLS

grant update (name, description, category_id, street_address, postal_code, city, lat, lng, phone, website,
              cover_url, logo_url, timezone, auto_confirm)
  on public.businesses to authenticated;

grant insert, delete on public.business_members to authenticated;
grant update (role) on public.business_members to authenticated;

grant insert (user_id, managed_by_business, slug, display_name, title, bio, avatar_url, years_experience, is_public)
  on public.stylist_profiles to authenticated;
grant update (slug, display_name, title, bio, avatar_url, years_experience, is_public)
  on public.stylist_profiles to authenticated;

grant insert, update, delete on public.services, public.working_hours, public.pricing_rules to authenticated;
grant insert, delete on public.service_stylists to authenticated;

grant insert (business_id, service_id, title, description, terms, original_price_ore, deal_price_ore, quantity,
              starts_at, ends_at, valid_until, status)
  on public.deals to authenticated;
grant update (service_id, title, description, terms, original_price_ore, deal_price_ore, quantity,
              starts_at, ends_at, valid_until, status)
  on public.deals to authenticated;
grant delete on public.deals to authenticated;

grant insert (business_id, stylist_id, media_type, media_url, thumbnail_url, duration_s, caption, status,
              published_at, created_by)
  on public.posts to authenticated;
grant update (media_url, thumbnail_url, duration_s, caption, status, published_at) on public.posts to authenticated;
grant delete on public.posts to authenticated;
grant insert, delete on public.post_services to authenticated;

grant insert, delete on public.business_follows, public.stylist_follows to authenticated;
grant update (notify_last_minute) on public.business_follows to authenticated;
grant update (notify_free_slots) on public.stylist_follows to authenticated;

grant delete on public.reviews to authenticated;

grant insert, delete on public.collections to authenticated;
grant update (name, is_private) on public.collections to authenticated;
grant insert, delete on public.collection_items to authenticated;

grant insert (owner_id, question, expires_at) on public.polls to authenticated;
grant delete on public.polls to authenticated;
grant insert on public.poll_options to authenticated;
grant insert, delete on public.poll_invites to authenticated;
grant insert on public.poll_votes to authenticated;
grant update (option_id) on public.poll_votes to authenticated;

grant update (status, weekdays, time_windows, notify_sms) on public.waitlist_entries to authenticated;

grant insert, delete on public.loyalty_programs to authenticated;
grant update (enabled, visits_required, reward_text, valid_months) on public.loyalty_programs to authenticated;

grant insert (user_id, code) on public.referral_codes to authenticated;
grant update (code) on public.referral_codes to authenticated;
grant delete on public.referral_codes to authenticated;

grant update (read_at) on public.notifications to authenticated;
grant delete on public.notifications to authenticated;

grant insert (user_id, query, filters, city) on public.search_queries to anon, authenticated;

-- ---------------------------------------------------------------------------
-- Functions
-- ---------------------------------------------------------------------------
-- Helpers used inside RLS policies must be executable by the roles that run queries.
grant execute on function
  public.is_platform_admin(),
  public.is_business_member(uuid, public.business_role[]),
  public.is_business_manager(uuid),
  public.business_is_public(uuid),
  public.is_stylist_self(uuid),
  public.stylist_works_at(uuid, uuid),
  public.can_manage_post(uuid, uuid),
  public.can_see_poll(uuid),
  public.is_poll_owner(uuid),
  public.entry_matches_offer(public.waitlist_entries, public.waitlist_offers),
  public.time_window_of(time)
to anon, authenticated;

-- Public read functions
grant execute on function
  public.get_free_slots(uuid, date, uuid),
  public.follower_count(uuid, uuid),
  public.waitlist_count(uuid)
to anon, authenticated;

-- Signed-in actions
grant execute on function
  public.create_business(text, text, uuid),
  public.invite_stylist(uuid, uuid, date),
  public.respond_to_membership(uuid, boolean),
  public.end_membership(uuid),
  public.create_booking(uuid, uuid, timestamptz, text),
  public.create_booking_with_friend(uuid, uuid, timestamptz, uuid, uuid, text),
  public.claim_friend_seat(text),
  public.cancel_booking(uuid),
  public.confirm_booking(uuid),
  public.complete_booking(uuid, boolean),
  public.business_create_booking(uuid, uuid, timestamptz, text, text, uuid),
  public.start_deal_purchase(uuid),
  public.create_gift_voucher(uuid, uuid, int, text, text, text, timestamptz),
  public.cancel_gift_voucher(uuid),
  public.claim_gift_voucher(text),
  public.submit_review(uuid, smallint, text, text, boolean, boolean),
  public.update_review_consent(uuid, boolean, boolean),
  public.reply_to_review(uuid, text),
  public.join_waitlist(uuid, uuid, smallint[], text[], boolean),
  public.claim_waitlist_offer(uuid),
  public.confirm_held_booking(uuid),
  public.release_hold(uuid),
  public.attribute_referral(text),
  public.my_credit_balance(),
  public.my_loyalty_cards(),
  public.redeem_loyalty_reward(uuid, uuid),
  public.admin_set_business_status(uuid, public.business_status, text),
  public.admin_moderate(text, uuid, boolean, text)
to authenticated;

-- Deliberately NOT granted (internal or service role only):
--   slot_price            – would leak floor prices if callable with made-up times
--   slot_is_bookable, expire_holds, waitlist_offer_recipients, waitlist_housekeeping,
--   delete_expired_polls, purge_old_search_queries, write_audit, trigger functions.
