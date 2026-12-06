-- Bokioo · 0010 · Instant booking by default
-- A free slot is a free slot: bookings are confirmed immediately unless the salon
-- has chosen to approve each booking itself (businesses.auto_confirm = false).
alter table public.businesses alter column auto_confirm set default true;
