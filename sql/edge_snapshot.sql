-- NOTE (Nov 23 2026): summary_cache.sql wraps public_summary and rumble_compare to serve a saved answer. If you paste this
-- file again, paste summary_cache.sql right after it (it notices and puts the wrapper back).
-- NOTE (Oct 28 2026): weather_counts.sql replaces the functions in this file with versions that leave out hours set aside for
-- wind or rain. If you paste this file again, paste weather_counts.sql right after it.
--
-- EDGE SNAPSHOT: two read-only functions that return, in ONE request, everything the public site shows,
-- so a Cloudflare function can fetch it every 15 seconds (or every few minutes) and hand the same copy to every visitor.
--
--   public_snapshot()          the newest reading of every station, its loud-event counts for the last hour and day, and the 311 total.
--                              Cloudflare asks for it every 15 seconds while someone is watching (functions/api/live.js).
--   public_summary(p_days)     the 30-day totals for the Gap and statistics pages, the leaderboard and the council email: events
--                              by kind, the loudest readings, and one line per station. Cloudflare asks for it every 5 minutes
--                              (functions/api/summary.js).
--
-- They read only what the site already reads with the public key: noise_logs, noise_hourly, stations and report_stats.
-- Nothing new is exposed. You can paste this WHOLE file; it only adds an index and the two functions, and changes no data.
-- Safe to run again.

-- An index for "events in the last N days across all stations". The per-station one (noise_logs_events_idx) already exists.
create index if not exists noise_logs_events_ts_idx
  on public.noise_logs ("timestamp" desc)
  where event_class is not null;

-- ===== PART 1: the live snapshot =============================================================================================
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

-- ===== PART 2: the 30-day summary ============================================================================================
create or replace function public.public_summary(p_days int default 30)
returns jsonb
language sql
stable
security invoker
set search_path = public
as $$
  with ev as (
    select n.station_id, n.event_class, n.dba, n.dbc
    from public.noise_logs n
    where n.is_siren = false
      and n.event_class is not null
      and n."timestamp" >= now() - make_interval(days => least(greatest(p_days, 1), 90))
  ),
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
                    order by n."timestamp" desc limit 1)
    ),
    'loud', jsonb_build_object(
      'flagged', (select count(*) from ev),
      'n100',    (select count(*) from ev where dba >= 100 or dbc >= 100),
      'max_dba', (select max(dba) from ev),
      'max_dbc', (select max(dbc) from ev)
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

-- Ask the API layer to notice the new functions right away (it usually does by itself within a minute).
notify pgrst, 'reload schema';

-- ===== TRY IT: run these one at a time in a fresh editor tab. Copy a statement WITHOUT the leading "--". ===================
-- The live snapshot (one row, one JSON value; open it in the viewer to read it):
--   select public.public_snapshot();
-- The 30-day summary:
--   select public.public_summary(30);
-- How big is each answer? (Both should be a few kilobytes, which is what makes the cache cheap.)
--   select pg_column_size(public.public_snapshot()) as snapshot_bytes, pg_column_size(public.public_summary(30)) as summary_bytes;
