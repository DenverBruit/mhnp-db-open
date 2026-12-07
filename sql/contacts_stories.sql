-- NEIGHBOR STORIES: two new columns on contacts for the contact form's "How does vehicle noise affect you?" box.
--
--   story           what the visitor wrote (optional, up to 2,000 characters)
--   story_share_ok  true only if they ticked "You may quote my story on this site, with only my first name and neighborhood"
--                   (off by default; without it, a story is for your eyes only)
--
-- Nothing is published automatically. You read stories here and decide later whether and where to show any.
-- The form's other limits (form_guards.sql) still apply. Paste the WHOLE file. Safe to run again.
-- Run this BEFORE pushing the new index.html. (The page only sends these fields when someone writes a story, so ordinary
-- messages keep working either way, but a story sent before this runs would fail.)

alter table public.contacts add column if not exists story text;
alter table public.contacts add column if not exists story_share_ok boolean not null default false;

alter table public.contacts drop constraint if exists contacts_story_limit;
alter table public.contacts add constraint contacts_story_limit
  check (char_length(coalesce(story, '')) <= 2000) not valid;

-- Only matters if insert rights on contacts were granted column by column; otherwise it changes nothing.
grant insert (story, story_share_ok) on public.contacts to anon, authenticated;

-- Ask the API to pick up the new columns right away.
notify pgrst, 'reload schema';

-- ===== READING THEM (one at a time, without the leading "--") ==============================================================
-- Every story, newest first:
--   select created_at, name, neighborhood, council_district, story_share_ok, story
--     from public.contacts where story is not null order by created_at desc;
-- Only the ones you may quote on the site (first name and neighborhood only):
--   select created_at, split_part(trim(name), ' ', 1) as first_name, neighborhood, story
--     from public.contacts where story is not null and story_share_ok order by created_at desc;
