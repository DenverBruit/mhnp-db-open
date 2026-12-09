-- PUBLIC LOCATION BUFFER: every monitor is shown, and reported to 311, at a hand-picked public point 2-3 blocks from where it
-- really is, on the same street, and described by a stretch of that street rather than a block.
--
--   segment          the stretch shown on the site and used in 311 report text, e.g. "W 32nd Ave to W 38th Ave" (public)
--   latitude/longitude   the PUBLIC pin: a hand-picked point (e.g. an intersection) 2-3 blocks away on the same street (public)
--   report_location  the address 311 reports are filed at: a real street address near the public point, ideally a business,
--                    church or other public building (never a home). Denver's 311 form does not accept intersections.
--   exact_latitude/exact_longitude   where the monitor really is (private; kept by stations_corridor.sql part 3)
--
-- Choosing a point: same street, same council district, at least ~250 m (about 2-3 blocks) from the monitor, and never at the
-- middle of the segment if the monitor is there (the midpoint of a stretch centred on the monitor gives it away).
--
-- Run PART 1 once (safe to re-run). Then PART 2 for each monitor. PART 3 is a check to run any time.
-- Needs stations_corridor.sql part 3 (the exact_ columns), which you have already run.

-- ===== PART 1: the new columns ==============================================================================================
alter table public.stations add column if not exists segment text;
alter table public.stations add column if not exists report_location text;
grant select (segment) on public.stations to anon;          -- the site shows the stretch; report_location stays private
notify pgrst, 'reload schema';

-- ===== PART 2: meter-01 (Federal Blvd, W 32nd Ave to W 40th Ave; map pin W 35th Ave & Federal Blvd; 311 reports at a public spot a few blocks away, set below) ===============================================
-- The coordinates below are an estimate from Denver's address grid. For an exact pin: in Google Maps, right-click the middle of
-- the W 35th Ave & Federal Blvd intersection, click the coordinates at the top of the menu (they are copied), and paste them in
-- place of 39.7661 and -105.0251 below.
update public.stations
   set exact_latitude  = coalesce(exact_latitude, latitude),     -- never lose the real position (no-op if already kept)
       exact_longitude = coalesce(exact_longitude, longitude)
 where id = 'meter-01';
update public.stations
   set segment         = 'W 32nd Ave to W 40th Ave',   -- widened from W 38th Ave on Nov 1 2026 (8 blocks; monitor not at the midpoint)
       latitude        = 39.7661,
       longitude       = -105.0251,
       report_location = '1250 Federal Blvd, Denver, CO 80211'   -- placeholder: use a public building or park a few blocks away, never a home or business
 where id = 'meter-01';
notify pgrst, 'reload schema';

-- For a new monitor later, the same three lines with its own values:
--   update public.stations set segment = '<from street> to <to street>', latitude = <lat>, longitude = <lng>,
--          report_location = '<a public building's street address>, Denver, CO <zip>' where id = '<station id>';

-- ===== PART 3: privacy check (read-only; run any time, and after adding a monitor) ==========================================
-- Every active monitor should say OK. "TOO CLOSE" = its public pin is under 250 m from where it really is.
select s.id,
       s.name,
       s.corridor,
       s.segment,
       s.report_location,
       round((6371000 * 2 * asin(sqrt(
             power(sin(radians(s.latitude - s.exact_latitude) / 2), 2)
           + cos(radians(s.exact_latitude)) * cos(radians(s.latitude)) * power(sin(radians(s.longitude - s.exact_longitude) / 2), 2)
       )))::numeric) as public_pin_metres_from_monitor,
       case
         when s.exact_latitude is null or s.exact_longitude is null then 'NO EXACT POSITION KEPT'
         when s.segment is null or s.report_location is null then 'MISSING segment / report_location'
         when 6371000 * 2 * asin(sqrt(
                power(sin(radians(s.latitude - s.exact_latitude) / 2), 2)
              + cos(radians(s.exact_latitude)) * cos(radians(s.latitude)) * power(sin(radians(s.longitude - s.exact_longitude) / 2), 2)
              )) < 250 then 'TOO CLOSE'
         else 'OK'
       end as status
from public.stations s
where s.is_active is true and coalesce(s.status, 'active') = 'active'
order by s.id;
