-- Bokioo · 0011 · Storage buckets and upload rules
--
-- media          public  posts, covers, logos.  Paths: business/<business_id>/…  or  stylist/<stylist_id>/…
-- avatars        public  profile pictures.      Path:  <user_id>/…
-- review-videos  public  review videos.         Path:  <user_id>/…   (only linked from a review with consent)
--
-- Anyone may view files in public buckets via their URL. Only the right people may
-- upload, replace or delete: salon members in their salon's folder, a stylist in
-- their own folder, a user in their own folder. File types and sizes are limited.

create or replace function public.try_uuid(p text)
returns uuid
language plpgsql
immutable
set search_path = ''
as $$
begin
  return p::uuid;
exception when others then
  return null;
end;
$$;
grant execute on function public.try_uuid(text) to anon, authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values
  ('media', 'media', true, 104857600,
   array['image/jpeg', 'image/png', 'image/webp', 'image/avif', 'video/mp4', 'video/quicktime', 'video/webm']),
  ('avatars', 'avatars', true, 5242880,
   array['image/jpeg', 'image/png', 'image/webp', 'image/avif']),
  ('review-videos', 'review-videos', true, 52428800,
   array['video/mp4', 'video/quicktime', 'video/webm'])
on conflict (id) do update
  set public = excluded.public,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

-- Who may write to a path in the media bucket
create or replace function public.can_write_media(p_name text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select case (storage.foldername(p_name))[1]
    when 'business' then public.is_business_member(public.try_uuid((storage.foldername(p_name))[2]))
    when 'stylist'  then public.is_stylist_self(public.try_uuid((storage.foldername(p_name))[2]))
                          or exists (select 1 from public.stylist_profiles s
                                     where s.id = public.try_uuid((storage.foldername(p_name))[2])
                                       and s.user_id is null and public.is_business_manager(s.managed_by_business))
    else false
  end;
$$;
grant execute on function public.can_write_media(text) to authenticated;

-- media
create policy "media: upload by owners" on storage.objects
  for insert to authenticated with check (bucket_id = 'media' and public.can_write_media(name));
create policy "media: replace by owners" on storage.objects
  for update to authenticated using (bucket_id = 'media' and public.can_write_media(name))
  with check (bucket_id = 'media' and public.can_write_media(name));
create policy "media: delete by owners" on storage.objects
  for delete to authenticated using (bucket_id = 'media' and public.can_write_media(name));
create policy "media: owners list" on storage.objects
  for select to authenticated using (bucket_id = 'media' and public.can_write_media(name));

-- avatars and review-videos: each user only in their own folder
create policy "own folder: upload" on storage.objects
  for insert to authenticated with check (
    bucket_id in ('avatars', 'review-videos') and (storage.foldername(name))[1] = auth.uid()::text
  );
create policy "own folder: replace" on storage.objects
  for update to authenticated
  using (bucket_id in ('avatars', 'review-videos') and (storage.foldername(name))[1] = auth.uid()::text)
  with check (bucket_id in ('avatars', 'review-videos') and (storage.foldername(name))[1] = auth.uid()::text);
create policy "own folder: delete" on storage.objects
  for delete to authenticated
  using (bucket_id in ('avatars', 'review-videos') and (storage.foldername(name))[1] = auth.uid()::text);
create policy "own folder: list" on storage.objects
  for select to authenticated
  using (bucket_id in ('avatars', 'review-videos') and (storage.foldername(name))[1] = auth.uid()::text);
