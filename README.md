# Bokioo

Swedish social discovery, booking and deals marketplace. Upptäck · boka · spara.

- **Design:** [Figma – Bokioo](https://www.figma.com/design/fX4iFke0YQWmMqepaGetQQ). Start at the **★ Start här** board.
- **Backend:** Supabase (Postgres + Auth + Storage + Edge Functions), EU region.
- **Frontend:** React + TypeScript + Tailwind (built with Lovable, connected to this repo and our own Supabase project). Expo app later on the same backend.

This repo currently holds the database: schema, Row Level Security, booking guards and a demo seed. See [`docs/LOVABLE_PROMPT.md`](docs/LOVABLE_PROMPT.md) for building the frontend.

## Set up the database

1. Install the [Supabase CLI](https://supabase.com/docs/guides/local-development/cli/getting-started).
2. `supabase link --project-ref <your-project-ref>`
3. In the dashboard, enable **pg_cron** (Database → Extensions) so the scheduled jobs are created.
4. `supabase db push` – applies everything in `supabase/migrations` in order.
5. Development/staging only: run `supabase/seed.sql` in the SQL editor for demo data.
6. Make yourself platform admin (SQL editor):
   ```sql
   insert into public.platform_admins (user_id)
   select id from auth.users where email = 'you@example.com';
   ```

No CLI? Paste each file from `supabase/migrations` into the SQL editor, in filename order.

## Rules the database enforces

| Rule | Where |
|---|---|
| RLS on every table; least-privilege grants per column | all migrations, `…09_grants.sql` |
| No double bookings – exclusion constraint on stylist + time | `bookings_no_overlap` in `…03` |
| The app never writes bookings directly; prices are computed on the server | `create_booking()` and friends |
| Smart-pricing floor price is never readable by customers | `pricing_rules` RLS, `slot_price()` not executable by app roles |
| A price drop never changes an existing booking | price stored on `bookings.price_ore` |
| Waitlist: everyone notified at once, first tap gets a real 5-minute hold | `claim_waitlist_offer()` in `…06` |
| Reviews only from a completed own booking, one per booking; salons reply but can't edit or delete | `submit_review()`, `reply_to_review()` |
| Video in a review needs explicit consent; marketing use is a separate, off-by-default consent | `reviews` checks |
| Stylist profiles belong to the person; salon links need both sides to accept | `staff_memberships`, `respond_to_membership()` |
| Loyalty stamp and referral credit only after a completed visit; no self-referral | `on_booking_rewards()` in `…07` |
| Admin actions are checked on the server and written to an append-only audit log | `admin_*()` and `admin_audit_log` in `…08` |
| Demo data is always flagged `is_demo`; bookings at a demo salon are demo bookings | `is_demo` columns, seed |
| Marketing opt-in starts unticked | `profiles.marketing_opt_in default false` |
| Polls disappear after 48 h; search queries are purged after 90 days | pg_cron jobs in `…08` |
| Uploads only into your own folder: `media/business/<id>/`, `media/stylist/<id>/`, `avatars/<user_id>/`, `review-videos/<user_id>/`; file types and sizes limited | `…11_storage.sql` |

**Never** put the service role key in the frontend or in a `VITE_` variable. It bypasses RLS.

## Functions the frontend calls (`supabase.rpc(...)`)

| Area | Functions |
|---|---|
| Booking | `get_free_slots`, `create_booking`, `create_booking_with_friend`, `claim_friend_seat`, `cancel_booking` |
| Salon | `create_business`, `confirm_booking`, `complete_booking`, `business_create_booking`, `invite_stylist`, `end_membership`, `reply_to_review`, `redeem_loyalty_reward` |
| Stylist | `respond_to_membership`, `end_membership` |
| Waitlist | `join_waitlist`, `claim_waitlist_offer`, `confirm_held_booking`, `release_hold`, `waitlist_count` |
| Deals & gifts | `start_deal_purchase`, `create_gift_voucher`, `cancel_gift_voucher`, `claim_gift_voucher` |
| Reviews | `submit_review`, `update_review_consent` |
| Loyalty & referrals | `my_loyalty_cards`, `attribute_referral`, `my_credit_balance` |
| Social | `follower_count` (+ plain table access to posts, follows, collections, polls) |
| Admin | `admin_set_business_status`, `admin_moderate` |

Errors are raised as short codes (`slot_taken`, `not_allowed`, `hold_expired`, …) for the frontend to translate into Swedish messages.

## Run the tests locally

The tests apply every migration to a throwaway PostgreSQL 16+ database with a small Supabase stand-in, then try to break the rules above as anon, customers, salon staff, stylists and admins.

```bash
PGHOST=localhost PGPORT=5432 PGUSER=postgres ./supabase/tests/run_local.sh
```

The run ends with `ALL TESTS PASSED`; any rule that leaks stops it with `TEST FAILED: …`.

## Not built yet

- Edge Functions: push/SMS fan-out for waitlist offers and last-minute slots, weekly digest, payments (Swish/Klarna/Stripe) and their webhooks, gift-voucher SMS.
- Applying the friend's first-visit discount and Bokioo-saldo at checkout.
- Map provider (Mapbox or MapLibre + OpenStreetMap).
