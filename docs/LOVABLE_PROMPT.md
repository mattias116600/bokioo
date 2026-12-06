# Prompt for Lovable

Paste everything below the line into a **new** Lovable project. Before you do:

1. In Lovable, **do not enable Lovable Cloud**. Connect your own Supabase project instead (Integrations → Supabase).
2. Connect the GitHub repo `mattias116600/bokioo` (Integrations → GitHub) so Lovable's code lands next to the database migrations.
3. Make sure `supabase db push` has been run, so the tables already exist.

---

Build the web app for **Bokioo**, a Swedish social discovery, booking and deals marketplace (think TikTok/Instagram + Let's Deal + Bokadirekt). All UI copy in Swedish.

**Design source:** https://www.figma.com/design/fX4iFke0YQWmMqepaGetQQ – start with the "★ Start här" board. It lists every screen by number, the design system and the rules. Match the screens closely. Screens marked "ERSATT" are replaced; use 57 (Hem) and 58 (Upptäck) as the defaults.

**Stack:** React + TypeScript + Vite + Tailwind, Supabase JS client. Mobile-first, 390 px designs, with the desktop screens for ≥1024 px.

**Design tokens (from Figma variables):**
- Colours: forest/900 #102D25, forest/700 #173F32, forest/500 (accent green), sage/300 #B7D9C6, sage/100, paper #F7F7F3, white #FFFFFF, ink #171B19, ink-muted #5F6761, line #E8EBE7, amber for last-minute prices.
- Fonts: Fraunces (display, prices) and Familjen Grotesk (UI), both from Google Fonts.
- Logo: the "boki" wordmark followed by a filled circle and a ring (booked slot + free slot). Export it from the Logo component in Figma.
- Signature elements: the time strip (free times under every post), the perforated coupon, the green avatar ring = free slot today.

**The database already exists. Do not create, alter or drop tables, policies or functions, and do not write new migrations.** If something is missing, stop and tell me instead.
- Read data with normal Supabase queries. Row Level Security decides what each user sees.
- All bookings, waitlist, deals, gifts, reviews and admin actions go through RPC functions (`supabase.rpc('create_booking', …)` etc.). The list is in README.md. Never insert into `bookings` directly.
- Prices are in öre (integer). Format as "650 kr".
- Map these error codes to Swedish messages: `slot_taken` → "Tiden hann bokas av någon annan", `hold_expired` → "Tiden släpptes – du står kvar i kön", `not_allowed` → "Du har inte behörighet", `offer_not_available` → "Någon hann före".
- Use only the anon/publishable key in the frontend. Never the service role key.

**Honesty rules (non-negotiable):**
- Everything with `is_demo = true` shows a "Demo" badge. Never present demo bookings or numbers as real.
- No fake success messages: show success only after the RPC returns without error.
- No fake countdowns or invented demand. The waitlist timer shows the real `hold_expires_at`.
- The feed ends with "Du har sett allt nytt" – no infinite filler.
- Marketing opt-in checkboxes start unticked. Video-review consent checkboxes start unticked.

**Build order:**
1. Auth (screens 23–25): e-mail magic link + Google/Apple; profile is created automatically by the database.
2. Customer mobile: Hem (57, 63), Upptäck (58, with the list and map modes, 53), Företagsprofil (39, desktop 05), Stylistprofil (47), the booking flow (06.1–06.7) using `get_free_slots` and `create_booking`, Mina bokningar (09, 52), Kundprofil (10). Desktop versions: 03, 07, 08.
3. Erbjudanden (40), Sista minuten (46), Väntelista (48–50), Notiser (41). States for empty/loading/error: 36.
4. Business dashboard (11–17, 26–31, 45, 51) and business mobile (43–44).
5. Admin (18–22, 32–35): only for users in `platform_admins`; every action calls the `admin_*` functions, which check permissions on the server.
6. Engagement features: Ge bort (54), Tipsa & tjäna (55), Videoomdöme (56), Stammis (59), Vilken ska jag ta? (60), Din vecka (61), Inspo (62).

Start with steps 1 and 2 and show me before continuing.
