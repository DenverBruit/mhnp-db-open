-- NOTE (Nov 23 2026): summary_cache.sql wraps public_summary and rumble_compare to serve a saved answer. If you paste this
-- file again, paste summary_cache.sql right after it (it notices and puts the wrapper back).
-- WEATHER COUNTS: the site's numbers leave out loud events recorded in hours set aside for wind or rain.
--
-- WHY: wind across a microphone looks like an intense rumble (lots of dBC, little dBA). weather_flags.sql marks those hours;
-- this file makes the site's counts skip them. Nothing is deleted: the events stay in noise_logs, the CSV download marks
-- them (Weather_Set_Aside), and research users can still see them.
--
-- WHAT IT CHANGES (same names, same answers, minus the set-aside hours):
--   in_weather_set_aside(station, time)   true when that hour is set aside. The rule itself stays in weather_is_bad()
--                                          (weather_flags.sql): change it there and every count follows.
--   public_snapshot()    the map tags' last-hour and last-24-hour counts
--   public_summary(n)    Key Findings, Loudest Streets, the council email, the share-of-traffic line. Also adds
--                         'weather': how many events were set aside, so How It Works can show the live share.
--   rumble_compare(n)    the "rumble hides in dBA" card (rumbles in set-aside hours left out; ordinary traffic unchanged)
--   audio_group_counts   the "what made the noise" shares in Key Findings and the station panel (added Oct 29 2026)
-- The station panel does the same in the page itself (index.html).
--
-- The hour that is happening now has no weather yet (it arrives after the hour ends), so its events count until then.
--
-- NEEDS: weather_flags.sql and edge_snapshot.sql already run. Paste this WHOLE file and press Run. Safe to run again.
-- UNDO: paste edge_snapshot.sql and rumble_compare.sql again (audio_group_counts: the same function without the weather line).

-- ===== the one test everything uses ======================================================================================
create or replace function public.in_weather_set_aside(p_station text, p_ts timestamptz)
returns boolean
language sql
stable
security invoker
set search_path = public
as $$
  select exists (select 1 from public.weather_flags f
                 where f.station_id = p_station and f.hour_start = date_trunc('hour', p_ts) and f.set_aside)
$$;
grant execute on function public.in_weather_set_aside(text, timestamptz) to anon, authenticated;

-- ===== the live snapshot (map tags) ======================================================================================
create or replace function public.public_snapshot()
returns jsonb
language sql
stable
security invoker
set search_path = public
as $$
  with ev as (
    select station_id,
           sum(case when is_siren = false and event_class in ('A', 'A_LF') and "timestamp" >= now() - interval '1 hour' then 1 else 0 end) as hour_a,
           sum(case when is_siren = false and event_class = 'LF' and "timestamp" >= now() - interval '1 hour' then 1 else 0 end) as hour_lf,
           sum(case when is_siren = false and event_class in ('A', 'A_LF') then 1 else 0 end) as day_a,
           sum(case when is_siren = false and event_class = 'LF' then 1 else 0 end) as day_lf,
           sum(case when is_siren = true then 1 else 0 end) as sirens
    from public.noise_logs
    where event_class is not null and "timestamp" >= now() - interval '24 hours'
      and not public.in_weather_set_aside(station_id, "timestamp")
    group by station_id
  )
  select jsonb_build_object(
    'generated_at', now(),
    'total_311', (select coalesce(sum(r.total_submitted), 0) from public.report_stats r),
    'stations', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', s.id,
               'ts',  (select n."timestamp" from public.noise_logs n where n.station_id = s.id order by n."timestamp" desc limit 1),
               'dba', (select n.dba         from public.noise_logs n where n.station_id = s.id order by n."timestamp" desc limit 1),
               'dbc', (select n.dbc         from public.noise_logs n where n.station_id = s.id order by n."timestamp" desc limit 1),
               'hour_a',  coalesce(e.hour_a, 0),
               'hour_lf', coalesce(e.hour_lf, 0),
               'day_a',   coalesce(e.day_a, 0),
               'day_lf',  coalesce(e.day_lf, 0),
               'sirens',  coalesce(e.sirens, 0)
             ) order by s.id)
      from public.stations s
      left join ev e on e.station_id = s.id
      where s.is_active is true
    ), '[]'::jsonb)
  );
$$;

-- ===== the summary (Key Findings and the other site-wide numbers) ========================================================
create or replace function public.public_summary(p_days int default 30)
returns jsonb
language sql
stable
security invoker
set search_path = public
as $$
  with raw as (
    select n.station_id, n.event_class, n.dba, n.dbc, n."timestamp",
           public.in_weather_set_aside(n.station_id, n."timestamp") as wx
    from public.noise_logs n
    where n.is_siren = false
      and n.event_class is not null
      and n."timestamp" >= now() - make_interval(days => least(greatest(p_days, 1), 90))
  ),
  ev as (select * from raw where not wx),
  per as (
    select station_id,
           sum(case when event_class in ('A', 'A_LF') then 1 else 0 end) as a,
           sum(case when event_class = 'LF' then 1 else 0 end) as lf,
           max(case when event_class in ('A', 'A_LF') then dba end) as peak_a
    from ev
    group by station_id
  )
  select jsonb_build_object(
    'generated_at', now(),
    'days', least(greatest(p_days, 1), 90),
    'total_311', (select coalesce(sum(r.total_submitted), 0) from public.report_stats r),
    'flagged', jsonb_build_object(
      'a',  (select count(*) from ev where event_class in ('A', 'A_LF')),
      'lf', (select count(*) from ev where event_class = 'LF'),
      'latest_lf', (select jsonb_build_object('timestamp', n."timestamp", 'station_id', n.station_id, 'dba', n.dba, 'dbc', n.dbc)
                    from public.noise_logs n
                    where n.is_siren = false and n.event_class = 'LF'
                      and not public.in_weather_set_aside(n.station_id, n."timestamp")
                    order by n."timestamp" desc limit 1)
    ),
    'loud', jsonb_build_object(
      'flagged', (select count(*) from ev),
      'n100',    (select count(*) from ev where dba >= 100 or dbc >= 100),
      'max_dba', (select max(dba) from ev),
      'max_dbc', (select max(dbc) from ev)
    ),
    'weather', jsonb_build_object(
      'set_aside',    (select count(*) from raw where wx),
      'set_aside_lf', (select count(*) from raw where wx and event_class = 'LF'),
      'all_events',   (select count(*) from raw)
    ),
    'stations', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', s.id,
               'a',  coalesce(p.a, 0),
               'lf', coalesce(p.lf, 0),
               'peak_a', p.peak_a,
               'first_reading', (select min(t.first_at) from (
                                   select min(h.hour_start) as first_at from public.noise_hourly h where h.station_id = s.id
                                   union all
                                   select min(n."timestamp") from public.noise_logs n where n.station_id = s.id) t)
             ) order by s.id)
      from public.stations s
      left join per p on p.station_id = s.id
      where s.is_active is true
    ), '[]'::jsonb)
  );
$$;

grant execute on function public.public_snapshot() to anon, authenticated;
grant execute on function public.public_summary(int) to anon, authenticated;

-- ===== the "rumble hides in dBA" card ====================================================================================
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
      and not public.in_weather_set_aside(l.station_id, l."timestamp")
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

-- ===== what made the noise (audio groups) =================================================================================
-- Same answer as before (it was made directly in the SQL editor), minus set-aside hours.
create or replace function public.audio_group_counts(p_station text default null, p_days integer default 30)
returns table (audio_group text, a_only bigint, a_lf bigint, lf_only bigint)
language sql
stable
set search_path = public
as $$
  select
    coalesce(n.audio_group, 'unlabeled'),
    count(*) filter (where n.event_class = 'A'),
    count(*) filter (where n.event_class = 'A_LF'),
    count(*) filter (where n.event_class = 'LF')
  from noise_logs n
  where n.event_class is not null
    and n.is_siren is not true
    and (p_station is null or n.station_id = p_station)
    and n."timestamp" >= now() - make_interval(days => least(greatest(p_days, 1), 90))
    and not public.in_weather_set_aside(n.station_id, n."timestamp")
  group by 1
  order by 1
$$;
-- closed to the public: it reads the sound labels (label_privacy.sql, Dec 2 2026)
revoke execute on function public.audio_group_counts(text, integer) from public, anon, authenticated;

notify pgrst, 'reload schema';

-- ===== CHECK (run on its own afterwards): how many of the last 14 days' loud events were set aside ========================
--   select public.public_summary(14) -> 'weather';
