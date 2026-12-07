-- NOTE (Nov 23 2026): summary_cache.sql wraps public_summary and rumble_compare to serve a saved answer. If you paste this
-- file again, paste summary_cache.sql right after it (it notices and puts the wrapper back).
-- NOTE (Oct 28 2026): weather_counts.sql replaces the functions in this file with versions that leave out hours set aside for
-- wind or rain. If you paste this file again, paste weather_counts.sql right after it.
--
-- RUMBLE_COMPARE: the numbers behind the "On the street: rumble hides in dBA" card on the Volume vs. Rumble page.
--
-- WHY: the card used to download every routine reading of the last 3 days into each visitor's browser (about 16,000 rows
-- for one monitor, about 180,000 with eleven) and do the math there. That is slow, uses a lot of Supabase egress, and with
-- many monitors it ran out of room and only saw the latest half-day. This function does the same math inside the database
-- and returns one small row per monitor.
--
-- WHAT IT RETURNS, per station, over the last p_days days (default 3, allowed 1 to 3, because routine readings are kept 72 h):
--   routine_n     routine readings (event_class is null) with both dBA and dBC
--   traffic_dba   90th percentile of those dBA readings  ("ordinary traffic at a busy moment")
--   traffic_dbc   90th percentile of those dBC readings
--   rumble_n      intense-rumble events (event_class = 'LF'), sirens left out
--   rumble_dba    median dBA of those events              ("a typical intense rumble")
--   rumble_dbc    median dBC of those events
-- These are the same definitions the page used before, so the card shows the same numbers, just from all the data.
--
-- SAFETY: read-only. It runs with the rights of whoever calls it (security invoker), and the public key can already read
-- noise_logs, so it exposes nothing new: it only saves the browser from downloading the rows. Safe to run more than once.
--
-- HOW: paste this whole file into the Supabase SQL editor and press Run. Then run the test at the bottom on its own.
-- The page works before and after: until this function exists it falls back to the old download.

create or replace function public.rumble_compare(p_days integer default 3)
returns table (
  station_id  text,
  routine_n   bigint,
  traffic_dba numeric,
  traffic_dbc numeric,
  rumble_n    bigint,
  rumble_dba  numeric,
  rumble_dbc  numeric
)
language sql
stable
security invoker
set search_path = public
as $$
  with win as (
    select now() - make_interval(days => greatest(1, least(coalesce(p_days, 3), 3))) as since
  ),
  routine as (
    select l.station_id::text as station_id,
           count(*) as n,
           percentile_cont(0.9) within group (order by l.dba::double precision) as p90_dba,
           percentile_cont(0.9) within group (order by l.dbc::double precision) as p90_dbc
    from public.noise_logs l, win
    where l."timestamp" >= win.since
      and l.event_class is null
      and l.dba is not null and l.dbc is not null
    group by 1
  ),
  rumble as (
    select l.station_id::text as station_id,
           count(*) as n,
           percentile_cont(0.5) within group (order by l.dba::double precision) as med_dba,
           percentile_cont(0.5) within group (order by l.dbc::double precision) as med_dbc
    from public.noise_logs l, win
    where l."timestamp" >= win.since
      and l.event_class = 'LF'
      and l.is_siren is not true
      and l.dba is not null and l.dbc is not null
    group by 1
  )
  select coalesce(r.station_id, f.station_id),
         coalesce(r.n, 0),
         round(r.p90_dba::numeric, 1),
         round(r.p90_dbc::numeric, 1),
         coalesce(f.n, 0),
         round(f.med_dba::numeric, 1),
         round(f.med_dbc::numeric, 1)
  from routine r
  full join rumble f on f.station_id = r.station_id
  order by 1;
$$;

revoke all on function public.rumble_compare(integer) from public;
grant execute on function public.rumble_compare(integer) to anon, authenticated;

-- TEST (run on its own after the part above). Expect one row per monitor that reported in the last 3 days. For Federal Blvd
-- (meter-01) on Oct 24 2026 the page computed about: traffic 70 dBA / 77.5 dBC, rumble 70 dBA / 88 dBC, about 1,240 rumbles.
--
--   select * from public.rumble_compare(3);
