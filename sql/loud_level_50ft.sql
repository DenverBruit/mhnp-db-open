-- LOUDEST 1% AT 50 FT: for the "Where it's worst" point on Key Findings (added Nov 8 2026).
--
-- WHAT IT RETURNS, per monitor: the p_pct percentile (default 0.99, the loudest 1%) of the dBA peak of its very loud passes
-- (event classes A and A_LF, any hour) over the last p_days days (default 14, the window every site-wide summary uses),
-- adjusted to 50 ft from the lane with distance_adjust_db (distance_norm.sql: 20 x log10(distance / 50)), so monitors at
-- different distances compare fairly. Sirens and times set aside for wind or rain are left out, as in night_loud_level.
-- Also: how many passes it is based on (the page shows the figure only from 100), and the distance adjustment used.
--
-- Why the loudest 1% and not the single loudest pass: one glitch or one odd night sets a maximum; the 99th percentile
-- needs several passes that loud. Same choice as the "who lives within reach" estimate.
--
-- Read-only and public like the event log. Needs distance_norm.sql and weather_counts.sql (in_weather_set_aside).
-- Paste the whole file and press Run. Safe to run again.

create or replace function public.loud_level_50ft(p_days int default 14, p_pct real default 0.99)
returns table (station_id text, level_dba_50ft real, events bigint, adjust_db real)
language sql
stable
security invoker
set search_path = public
as $$
  select l.station_id,
         round((percentile_cont(least(greatest(coalesce(p_pct, 0.99), 0.5), 0.999)) within group (order by l.dba)
                + coalesce(public.distance_adjust_db(l.station_id, 50), 0))::numeric, 1)::real,
         count(*),
         coalesce(public.distance_adjust_db(l.station_id, 50), 0)
  from public.noise_logs l
  where l.event_class in ('A', 'A_LF')
    and l.is_siren is not true
    and l."timestamp" >= now() - make_interval(days => least(greatest(coalesce(p_days, 14), 7), 90))
    and not public.in_weather_set_aside(l.station_id, l."timestamp")
  group by l.station_id
  order by 1
$$;
grant execute on function public.loud_level_50ft(int, real) to anon, authenticated;

notify pgrst, 'reload schema';

-- CHECK (run on its own). Federal, Nov 8 2026 test data: about 98-99 dBA from roughly 350+ passes.
--   select * from public.loud_level_50ft(14);
