-- STATIONS TRAFFIC: how many vehicles pass each monitor on an average day, so the site can show loud events as a share of
-- all passing traffic ("about 1 in 100 vehicles") instead of a bare count that sounds like everyone.
--
-- Run in the Supabase SQL editor. Safe to re-run. The site works before and after this is run: until the columns exist,
-- the traffic comparison simply doesn't show.
--
-- WHERE THE NUMBER COMES FROM: CDOT's annual average daily traffic (AADT) for the highway segment the monitor is on, both
-- directions combined. Look it up on the OTIS Traffic Data Explorer (https://dtdapps.codot.gov/otis/trafficdata): click the
-- street at the monitor's block and read the AADT for that station. Round to the nearest 1,000. For a city street that isn't a
-- state highway, use Denver's or DRCOG's count for the nearest location instead and say so in traffic_source.

alter table public.stations add column if not exists daily_traffic integer;
alter table public.stations add column if not exists traffic_source text;

alter table public.stations drop constraint if exists stations_daily_traffic_check;
alter table public.stations add constraint stations_daily_traffic_check
  check (daily_traffic is null or (daily_traffic >= 500 and daily_traffic <= 300000));

alter table public.stations drop constraint if exists stations_traffic_source_check;
alter table public.stations add constraint stations_traffic_source_check
  check (traffic_source is null or char_length(traffic_source) <= 60);

comment on column public.stations.daily_traffic is
  'Average vehicles per day past the monitor, both directions (CDOT AADT for the segment). Public. NULL = not looked up yet.';
comment on column public.stations.traffic_source is
  'Short source label shown on the site, e.g. ''CDOT 2024''. Public.';

grant select (daily_traffic, traffic_source) on public.stations to anon;

-- meter-01, Federal Blvd from W 32nd to W 38th Ave. CDOT 2024 AADT for US 287 (Federal Blvd) is 28,000 on the segment around
-- W 31st-35th Ave (station 105217) and 35,000 around W 35th-39th Ave (station 105220). 30,000 covers the stretch either way;
-- switch to the exact segment's figure once you've confirmed on OTIS which one the monitor sits in.
update public.stations set daily_traffic = 30000, traffic_source = 'CDOT 2024' where id = 'meter-01';

notify pgrst, 'reload schema';

-- For each new monitor (one line, no code changes):
--   update public.stations set daily_traffic = <AADT rounded to 1,000>, traffic_source = 'CDOT 2024' where id = 'meter-0N';

-- Check what the site will show:
--   select id, corridor, segment, daily_traffic, traffic_source from public.stations order by id;
