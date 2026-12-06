-- Bokioo · DEMO SEED
-- Every row here is demo data: is_demo = true, and the app must show the "Demo" badge.
-- There are deliberately NO demo customers or bookings in the database: demo bookings
-- are rendered client-side in demo mode, so a simulated booking can never be mistaken
-- for a real one. Run this only in development or staging projects.

insert into public.categories (slug, name_sv, sort_order) values
  ('frisor', 'Frisör', 1), ('barberare', 'Barberare', 2), ('skonhet', 'Skönhet', 3), ('naglar', 'Naglar', 4),
  ('hudvard', 'Hudvård', 5), ('fransar-bryn', 'Fransar & bryn', 6), ('massage', 'Massage', 7),
  ('traning', 'Träning & PT', 8), ('cafe', 'Café', 9), ('bilvard', 'Bilvård', 10), ('stadning', 'Städning', 11)
on conflict (slug) do nothing;

do $$
declare
  b_nordic uuid; b_klipp uuid; b_harat uuid; b_ro uuid; b_glow uuid;
  s_amira uuid; s_jonas uuid; s_elin uuid; s_sofia uuid; s_noah uuid; s_ali uuid;
  v_dam uuid; v_herr uuid; v_bal uuid; v_fargning uuid; v_massage uuid; v_ansikte uuid; v_klipp uuid;
begin
  insert into public.businesses (slug, name, description, category_id, street_address, postal_code, city, lat, lng, status, is_demo, auto_confirm)
  values ('studio-nordic', 'Studio Nordic', 'Klipp, färg och balayage på Södermalm. Lugnt tempo, ärliga råd.',
          (select id from public.categories where slug = 'frisor'), 'Götgatan 41', '118 26', 'Stockholm', 59.3149, 18.0733, 'active', true, false)
  returning id into b_nordic;
  insert into public.businesses (slug, name, description, category_id, street_address, postal_code, city, lat, lng, status, is_demo, auto_confirm)
  values ('klipp-co-soder', 'Klipp & Co Söder', 'Snabba klippningar utan krångel.',
          (select id from public.categories where slug = 'frisor'), 'Skånegatan 70', '116 37', 'Stockholm', 59.3127, 18.0820, 'active', true, true)
  returning id into b_klipp;
  insert into public.businesses (slug, name, description, category_id, street_address, postal_code, city, lat, lng, status, is_demo, auto_confirm)
  values ('harateljen', 'Hårateljén', 'Barberare och herrfrisör vid Mariatorget.',
          (select id from public.categories where slug = 'barberare'), 'Swedenborgsgatan 8', '118 48', 'Stockholm', 59.3171, 18.0634, 'active', true, true)
  returning id into b_harat;
  insert into public.businesses (slug, name, description, category_id, street_address, postal_code, city, lat, lng, status, is_demo, auto_confirm)
  values ('ro-massage', 'Ro Massage', 'Klassisk massage och djupvävnad.',
          (select id from public.categories where slug = 'massage'), 'Folkungagatan 92', '116 30', 'Stockholm', 59.3141, 18.0858, 'active', true, true)
  returning id into b_ro;
  insert into public.businesses (slug, name, description, category_id, street_address, postal_code, city, lat, lng, status, is_demo, auto_confirm)
  values ('glow-hudvard', 'Glow Hudvård', 'Ansiktsbehandlingar och hudanalys.',
          (select id from public.categories where slug = 'hudvard'), 'Hornsgatan 120', '117 28', 'Stockholm', 59.3178, 18.0451, 'active', true, true)
  returning id into b_glow;

  insert into public.subscriptions (business_id, plan) values
    (b_nordic, 'pro'), (b_klipp, 'bas'), (b_harat, 'bas'), (b_ro, 'gratis'), (b_glow, 'bas');

  -- Stylists managed by their salon until they claim the profile with their own account
  insert into public.stylist_profiles (managed_by_business, slug, display_name, title, bio, years_experience, is_demo) values
    (b_nordic, 'amira-haddad', 'Amira Haddad', 'Frisör · balayage och lugg', 'Jag frågar mycket innan jag klipper.', 9, true) returning id into s_amira;
  insert into public.stylist_profiles (managed_by_business, slug, display_name, title, years_experience, is_demo) values
    (b_nordic, 'jonas-lind', 'Jonas Lind', 'Herrfrisör', 6, true) returning id into s_jonas;
  insert into public.stylist_profiles (managed_by_business, slug, display_name, title, years_experience, is_demo) values
    (b_nordic, 'elin-strom', 'Elin Ström', 'Frisör · lugg och styling', 4, true) returning id into s_elin;
  insert into public.stylist_profiles (managed_by_business, slug, display_name, title, years_experience, is_demo) values
    (b_glow, 'sofia-kask', 'Sofia Kask', 'Hudterapeut', 7, true) returning id into s_sofia;
  insert into public.stylist_profiles (managed_by_business, slug, display_name, title, years_experience, is_demo) values
    (b_harat, 'noah-berg', 'Noah Berg', 'Barberare', 5, true) returning id into s_noah;
  insert into public.stylist_profiles (managed_by_business, slug, display_name, title, years_experience, is_demo) values
    (b_ro, 'ali-rahimi', 'Ali Rahimi', 'Massör', 11, true) returning id into s_ali;

  insert into public.staff_memberships (business_id, stylist_id, status, starts_on, accepted_at) values
    (b_nordic, s_amira, 'active', '2026-08-01', now()), (b_nordic, s_jonas, 'active', '2024-03-01', now()),
    (b_nordic, s_elin, 'active', '2025-01-15', now()), (b_glow, s_sofia, 'active', '2023-09-01', now()),
    (b_harat, s_noah, 'active', '2022-05-01', now()), (b_ro, s_ali, 'active', '2021-02-01', now());

  insert into public.services (business_id, name, duration_min, price_ore, rebook_interval_weeks, sort_order) values
    (b_nordic, 'Damklippning', 45, 65000, 6, 1) returning id into v_dam;
  insert into public.services (business_id, name, duration_min, price_ore, rebook_interval_weeks, sort_order) values
    (b_nordic, 'Herrklippning', 30, 45000, 4, 2) returning id into v_herr;
  insert into public.services (business_id, name, duration_min, price_ore, rebook_interval_weeks, sort_order) values
    (b_nordic, 'Balayage inkl. klippning', 180, 189500, 12, 3) returning id into v_bal;
  insert into public.services (business_id, name, duration_min, price_ore, sort_order) values
    (b_nordic, 'Färgning & toning', 120, 129500, 4) returning id into v_fargning;
  insert into public.services (business_id, name, duration_min, price_ore, rebook_interval_weeks) values
    (b_klipp, 'Klippning', 30, 39500, 5) returning id into v_klipp;
  insert into public.services (business_id, name, duration_min, price_ore, rebook_interval_weeks) values
    (b_harat, 'Herrklippning', 30, 45000, 4);
  insert into public.services (business_id, name, duration_min, price_ore) values
    (b_ro, 'Klassisk massage 50 min', 50, 79500) returning id into v_massage;
  insert into public.services (business_id, name, duration_min, price_ore) values
    (b_glow, 'Ansiktsbehandling 60 min', 60, 109500) returning id into v_ansikte;

  insert into public.service_stylists (service_id, stylist_id) values
    (v_dam, s_amira), (v_dam, s_elin), (v_bal, s_amira), (v_fargning, s_amira), (v_fargning, s_elin), (v_herr, s_jonas);

  -- Working hours: weekdays 09–18, Saturday 10–15
  insert into public.working_hours (business_id, stylist_id, weekday, start_time, end_time)
  select m.business_id, m.stylist_id, d, '09:00', '18:00'
  from public.staff_memberships m, generate_series(1, 5) d where m.business_id in (b_nordic, b_klipp, b_harat, b_ro, b_glow);
  insert into public.working_hours (business_id, stylist_id, weekday, start_time, end_time)
  select m.business_id, m.stylist_id, 6, '10:00', '15:00'
  from public.staff_memberships m where m.business_id in (b_nordic, b_harat);

  -- Smart pricing (screen 45): floor never shown to customers
  insert into public.pricing_rules (business_id, service_id, floor_price_ore, start_hours_before, steps) values
    (b_nordic, v_dam, 49500, 24, 3), (b_nordic, v_bal, 145000, 48, 3), (b_nordic, v_herr, 38000, 12, 2),
    (b_ro, v_massage, 59500, 24, 3), (b_glow, v_ansikte, 79500, 24, 3);

  -- Stammis (screen 59)
  insert into public.loyalty_programs (business_id, visits_required, reward_text) values
    (b_nordic, 6, '20 % på valfri tjänst vid 6:e besöket'),
    (b_harat, 6, 'Gratis skäggtrim vid 6:e besöket'),
    (b_ro, 5, '30 minuter extra vid 5:e besöket');

  -- Deals (Kupongen)
  insert into public.deals (business_id, service_id, title, description, original_price_ore, deal_price_ore, quantity,
                            starts_at, ends_at, valid_until, status, is_demo) values
    (b_ro, v_massage, 'Klassisk massage 50 min', 'Gäller vardagar före 15.', 79500, 54500, 50,
     now(), now() + interval '14 days', (now() + interval '6 months')::date, 'active', true),
    (b_glow, v_ansikte, 'Hydrafacial 60 min', 'Inkl. hudanalys.', 129500, 89500, 30,
     now(), now() + interval '10 days', (now() + interval '6 months')::date, 'active', true);

  -- Posts (media paths point to the Storage bucket "media"; upload the demo images there)
  insert into public.posts (business_id, stylist_id, media_type, media_url, caption, status, published_at, is_demo) values
    (b_nordic, s_amira, 'video', 'demo/balayage-3-manader.mp4', 'Balayage som växer ut snyggt – samma hår tre månader senare.', 'published', now() - interval '3 hours', true),
    (b_nordic, s_amira, 'image', 'demo/blunt-bob.jpg', 'Blunt bob – före/efter.', 'published', now() - interval '1 day', true),
    (b_ro, s_ali, 'image', 'demo/ro-massage-rum.jpg', 'Nytt behandlingsrum, lugnare än någonsin.', 'published', now() - interval '2 days', true);
end;
$$;
