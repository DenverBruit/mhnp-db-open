-- STATIONS ROAD OWNER: who manages the street each monitor is on, shown on the station panel and the "How the data works" list.
--
-- WHY: Denver's noise code and its police apply on every street in the city, but the owner of the street (CDOT on state
-- highways such as Federal Blvd / US 287, the City and County of Denver on city streets) decides who can change its design,
-- pavement and speed limit. Showing it keeps the comparison between streets honest, and a monitor on a city-managed street
-- removes the answer "that is a state highway".
--
-- RUN: paste the whole file into the Supabase SQL editor once. Safe to run again. Run it BEFORE publishing the website change
-- (the site also works if it is run after: until the column exists the page simply doesn't show an owner).
-- Order when several parts change: database (this file), then meters (nothing to do), then website.
-- Then add one line for every new monitor (see the end of this file).

alter table public.stations add column if not exists road_owner text;

alter table public.stations drop constraint if exists stations_road_owner_check;
alter table public.stations add constraint stations_road_owner_check
  check (road_owner is null or road_owner in ('CDOT', 'City', 'Other'));

comment on column public.stations.road_owner is
  'Public: who manages the street the monitor is on: ''CDOT'' (state highway), ''City'' (City and County of Denver, DOTI) or ''Other''. NULL = not checked yet.';

-- stations is read through column grants (stations_public_location.sql); road_owner joins the public columns
grant select (road_owner) on public.stations to anon, authenticated;

-- meter-01: Federal Blvd is US 287, a state highway (the traffic count in stations_traffic.sql is CDOT's for US 287).
update public.stations set road_owner = 'CDOT' where id = 'meter-01' and road_owner is null;

notify pgrst, 'reload schema';

-- For each new monitor (one line, no code changes). Check the street on CDOT's highway list or Denver's street map first:
--   update public.stations set road_owner = 'City' where id = 'meter-0N';     -- or 'CDOT' / 'Other'

-- Check what the site will show:
--   select id, corridor, segment, road_owner from public.stations order by id;
