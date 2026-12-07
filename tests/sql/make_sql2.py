ROLLUP_STMT = """with rows_in_window as (
    select r.station_id,
           date_trunc('hour', r."timestamp" at time zone 'UTC') at time zone 'UTC' as hour_start,
           r.dba, r.dbc, r.delta, r.event_class, r.is_siren
    from public.noise_logs r
    where r."timestamp" >= date_trunc('hour', now() at time zone 'UTC') at time zone 'UTC' - make_interval(hours => p_hours_back)
      and r."timestamp" <  date_trunc('hour', now() at time zone 'UTC') at time zone 'UTC'
      and r.station_id is not null
  ),
  hourly as (
    select station_id, hour_start,
           count(*)::int as readings,
           (count(*) filter (where event_class is not null and is_siren is not true))::int as events,
           (count(*) filter (where is_siren is true))::int as sirens,
           (10 * log(avg(power(10::double precision, dba::double precision / 10.0))))::real as leq_dba,
           (10 * log(avg(power(10::double precision, dbc::double precision / 10.0)) filter (where dbc > 0)))::real as leq_dbc,
           max(dba) as max_dba,
           max(dbc) as max_dbc
    from rows_in_window
    group by station_id, hour_start
  ),
  bins as (
    select station_id, hour_start, least(30, greatest(-5, floor(delta)))::int as bin, count(*) as cnt
    from rows_in_window
    where is_siren is not true and delta is not null and dba >= 55 and dba < 85
    group by station_id, hour_start, bin
  ),
  hist as (
    select station_id, hour_start, jsonb_object_agg(bin::text, cnt) as delta_hist
    from bins
    group by station_id, hour_start
  )
  insert into public.noise_hourly (station_id, hour_start, readings, events, sirens, leq_dba, leq_dbc, max_dba, max_dbc, delta_hist)
  select h.station_id, h.hour_start, h.readings, h.events, h.sirens, h.leq_dba, h.leq_dbc, h.max_dba, h.max_dbc,
         coalesce(x.delta_hist, '{}'::jsonb)
  from hourly h
  left join hist x on x.station_id = h.station_id and x.hour_start = h.hour_start
  where true
  on conflict (station_id, hour_start) do update
    set readings = excluded.readings, events = excluded.events, sirens = excluded.sirens,
        leq_dba = excluded.leq_dba, leq_dbc = excluded.leq_dbc, max_dba = excluded.max_dba, max_dbc = excluded.max_dbc,
        delta_hist = excluded.delta_hist;"""

BASELINE_HYBRID = """with recent as (
      select least(30, greatest(-5, floor(d.delta)))::int as bin, count(*) as cnt
      from public.noise_logs d
      where d.station_id = p_station
        and d.is_siren is not true
        and d.delta is not null
        and d.dba >= p_min_dba
        and d.dba <  p_max_dba
        and d."timestamp" >= date_trunc('hour', now() at time zone 'UTC') at time zone 'UTC'
      group by bin
    ),
    past as (
      select (e.key)::int as bin, sum((e.value)::bigint) as cnt
      from public.noise_hourly h, jsonb_each_text(h.delta_hist) e
      where h.station_id = p_station
        and h.hour_start >= now() - make_interval(days => least(greatest(p_days, 1), 90))
        and h.hour_start <  date_trunc('hour', now() at time zone 'UTC') at time zone 'UTC'
      group by bin
    ),
    merged as (
      select bin, sum(cnt) as cnt
      from (select bin, cnt from recent union all select bin, cnt from past) u
      group by bin
    ),
    cum as (
      select bin, cnt, sum(cnt) over (order by bin) as upto, sum(cnt) over () as total
      from merged
    )
    select coalesce(max(total), 0)::bigint,
           (select c.bin + (0.5 * c.total - (c.upto - c.cnt)) / c.cnt from cum c where c.upto >= 0.5 * c.total order by c.bin limit 1)::real,
           (select c.bin + (0.9 * c.total - (c.upto - c.cnt)) / c.cnt from cum c where c.upto >= 0.9 * c.total order by c.bin limit 1)::real,
           (select sum(case when c.bin > floor(p_rule) then c.cnt
                            when c.bin = floor(p_rule) then c.cnt * (floor(p_rule) + 1 - p_rule)
                            else 0 end) / nullif(max(c.total), 0) from cum c)::real
    from cum;"""

BASELINE_LEGACY = """select count(*),
           (percentile_cont(0.5) within group (order by d.delta))::real,
           (percentile_cont(0.9) within group (order by d.delta))::real,
           (avg((d.delta > p_rule)::int))::real
    from public.noise_logs d
    where d.station_id = p_station
      and d.is_siren is not true
      and d.delta is not null
      and d.dba >= p_min_dba
      and d.dba <  p_max_dba
      and d."timestamp" >= now() - make_interval(days => least(greatest(p_days, 1), 90));"""

PRUNE_STMT = """delete from public.noise_logs
  where ctid in (
    select ctid from public.noise_logs
    where event_class is null
      and is_exceedance is not true
      and (dba is null or dba < p_legacy_dba)
      and "timestamp" < now() - make_interval(hours => greatest(p_keep_hours, 48))
    limit p_batch
  );"""

PART0B = '-- ===== PART 0b (read-only): where is the space going, and what is the event rate right now? =============================\n-- The editor shows only the last result of a run, so highlight and run these four one at a time.\n-- 1) Every index on noise_logs, biggest first. Look for two indexes on the same columns.\nselect i.indexrelid::regclass as index_name,\n       pg_size_pretty(pg_relation_size(i.indexrelid)) as size,\n       pg_get_indexdef(i.indexrelid) as definition\nfrom pg_index i\nwhere i.indrelid = \'public.noise_logs\'::regclass\norder by pg_relation_size(i.indexrelid) desc;\n\n-- 2) The table\'s rows, its indexes, and everything else.\nselect pg_size_pretty(pg_relation_size(\'public.noise_logs\')) as rows_on_disk,\n       pg_size_pretty(pg_total_relation_size(\'public.noise_logs\') - pg_table_size(\'public.noise_logs\')) as indexes,\n       pg_size_pretty(pg_table_size(\'public.noise_logs\') - pg_relation_size(\'public.noise_logs\')) as other;\n\n-- 3) Events and routine readings per day and station, last 14 days (Denver days): the event rate right now.\nselect (n."timestamp" at time zone \'America/Denver\')::date as day,\n       n.station_id,\n       count(*) filter (where n.event_class is not null or n.is_exceedance is true or n.dba >= 85) as events,\n       count(*) filter (where not (n.event_class is not null or n.is_exceedance is true or n.dba >= 85)) as routine_rows\nfrom public.noise_logs n\nwhere n."timestamp" >= now() - interval \'14 days\'\ngroup by 1, 2\norder by 1 desc, 2;\n\n-- 4) How big is an event that has audio labels? Older events have none, which pulls the average in Part 0 down.\nselect count(*) as events,\n       count(*) filter (where audio_labels is not null) as labelled_events,\n       round(avg(pg_column_size(audio_labels)) filter (where audio_labels is not null)) as avg_label_bytes,\n       round(avg(pg_column_size(n.*)) filter (where audio_labels is not null)) as bytes_per_labelled_event\nfrom public.noise_logs n\nwhere n.event_class is not null or n.is_exceedance is true or n.dba >= 85;\n\n'
PART0C = '-- ===== PART 0c: tidy the indexes, and keep a copy of the events (do this before Part 4) ============================\n-- The Part 0b listing showed two identical indexes on (station_id, timestamp desc): idx_noise_logs_station_timestamp\n-- (48 MB) and noise_logs_station_ts_idx (35 MB). One is enough. Drop the older, bigger one; the other is the one the\n-- migration files create, so keeping it means re-running a migration will not make a second copy. Run it alone:\n--   drop index if exists public.idx_noise_logs_station_timestamp;\n-- Is the wide index (station_id, timestamp, is_siren, dba), 86 MB, ever used? times_used counts uses since the database\n-- statistics were last reset. Part 4 and 5 shrink every index to a few MB anyway, so this only decides whether to keep it.\nselect s.indexrelname as index_name,\n       s.idx_scan as times_used,\n       pg_size_pretty(pg_relation_size(s.indexrelid)) as size\nfrom pg_stat_user_indexes s\nwhere s.relname = \'noise_logs\'\norder by s.idx_scan;\n-- A copy of every event, in case you want a safety net (trimming never touches events). Run it, then use the editor\'s\n-- Download CSV button:\n--   select * from public.noise_logs where event_class is not null or is_exceedance is true or dba >= 85 order by "timestamp";\n\n'
old = open("/MHNP/tmp/ret/noise_logs_retention_v1.sql").read()
part0 = old[old.index("-- ===== PART 0"): old.index("-- ===== PART 1")]

FILE = f"""-- Data retention for noise_logs. Run in the Supabase SQL editor, one numbered part at a time, in order.
--
-- What it does
--   * Every flagged event (any event_class, including sirens) is kept forever.
--   * The routine readings each Pi sends every 5 seconds (about 17,000 rows a day per station) are only needed for the
--     live display, so they are trimmed to the last N hours (72 by default, never less than 48).
--   * Before anything is removed, each hour is summarized into noise_hourly: readings received, the hour's average and
--     maximum level, event counts, and a small histogram of delta (dBC minus dBA) for ordinary readings. That is about
--     350 bytes an hour (roughly 3.5 MB a year per station). It keeps the proof that a station was running even when
--     it logged no events, the date it started, and the "typical delta" line on the charts with its full 14-day window.
--   * Old rows from before the event_class column existed, with a dBA at or above the threshold, are treated as events
--     and kept.
--
-- The delta histogram covers ordinary readings from 55 up to 85 dBA, the same band the site uses for the typical-delta line,
-- in 1 dB steps from -5 to 30. If you ever change the site's dBA threshold, tell me: summaries already written cannot be
-- re-binned. Until then the function quietly falls back to the readings that are still in the table.
--
-- Free-tier facts (Supabase pricing page, checked October 2026): 500 MB database per project, no automatic backups, and
-- writes are refused once the database is full. Pis keep unsent events in their own SQLite file and retry, so a full database
-- delays events rather than losing them, but it should not be allowed to happen.

{part0}{PART0B}{PART0C}-- ===== PART 1: the hourly summary table and the function that fills it ======================================
create table if not exists public.noise_hourly (
  station_id text        not null,
  hour_start timestamptz not null,           -- start of the UTC hour
  readings   integer     not null,           -- rows received in the hour (about 720 when a station reports every 5 s)
  events     integer     not null default 0, -- flagged events, sirens not counted
  sirens     integer     not null default 0,
  leq_dba    real,                           -- energy-average dBA of the hour's readings
  leq_dbc    real,
  max_dba    real,
  max_dbc    real,
  primary key (station_id, hour_start)
);
-- Also safe on a table made by an earlier version of this file:
alter table public.noise_hourly add column if not exists delta_hist jsonb not null default '{{}}'::jsonb;  -- {{"delta in dB": count}}
comment on table public.noise_hourly is 'One row per station per UTC hour, written by rollup_noise_hourly(). Kept forever, and tiny.';
comment on column public.noise_hourly.delta_hist is 'Counts of ordinary readings (55 to 85 dBA, no sirens) by whole-dB delta, clipped to -5..30.';

alter table public.noise_hourly enable row level security;
drop policy if exists "public can read hourly summaries" on public.noise_hourly;
create policy "public can read hourly summaries" on public.noise_hourly
  for select to anon, authenticated using (true);
revoke all on public.noise_hourly from anon, authenticated;
grant select on public.noise_hourly to anon, authenticated;

-- Summarizes the last p_hours_back completed hours (36 by default). Safe to run again: it recomputes those hours.
create or replace function public.rollup_noise_hourly(p_hours_back int default 36)
returns bigint
language plpgsql
set search_path = public
as $fn$
declare n bigint;
begin
  {ROLLUP_STMT}
  get diagnostics n = row_count;
  return n;
end
$fn$;

-- ===== PART 2: the typical-delta function now reads the summaries =========================================
-- Same name, same inputs and outputs as before, so the site needs no change. Completed hours come from the summaries
-- (so the window can still be 14 days after routine readings are trimmed); the hour in progress comes from the raw
-- readings. Median and 90th percentile are accurate to about half a dB. If someone asks for a dBA band other than
-- 55 to 85, it answers from the readings still in the table, as it did before.
create or replace function public.station_delta_baseline(
  p_station text,
  p_days    int  default 14,
  p_min_dba real default 55,
  p_max_dba real default 85,
  p_rule    real default 15
)
returns table (n bigint, median_delta real, p90_delta real, share_over_rule real)
language plpgsql
stable
security invoker
set search_path = public
as $fn$
begin
  if p_min_dba = 55 and p_max_dba = 85 then
    return query
    {BASELINE_HYBRID}
  else
    return query
    {BASELINE_LEGACY}
  end if;
end
$fn$;
revoke all on function public.station_delta_baseline(text, int, real, real, real) from public;
grant execute on function public.station_delta_baseline(text, int, real, real, real) to anon, authenticated;

-- ===== PART 3: the trimming function ======================================================================
-- Deletes routine readings older than p_keep_hours (never fewer than 48), at most p_batch rows per call.
-- It summarizes the recent hours first, so nothing is removed before its hour is in noise_hourly.
create or replace function public.prune_noise_logs(
  p_keep_hours int  default 72,
  p_batch      int  default 200000,
  p_legacy_dba real default 85
)
returns bigint
language plpgsql
set search_path = public
as $fn$
declare n bigint;
begin
  perform public.rollup_noise_hourly();
  {PRUNE_STMT}
  get diagnostics n = row_count;
  return n;
end
$fn$;

-- The public key must not be able to run the maintenance functions through the REST API.
revoke all on function public.rollup_noise_hourly(int) from public, anon, authenticated;
revoke all on function public.prune_noise_logs(int, int, real) from public, anon, authenticated;

-- ===== PART 4: first run (once) ===========================================================================
-- Run each line on its own. The first records every hour of history that is still in the table, including the delta
-- histograms, so the 14-day typical-delta line and the uptime record start complete. The second trims; if it returns
-- 200000, run it again until it returns 0. Do them in this order: once routine readings are gone their hours cannot be
-- summarized any more.
--   select public.rollup_noise_hourly(24 * 400);
--   select * from public.station_delta_baseline('meter-01');   -- note the numbers, then compare after trimming
--   select public.prune_noise_logs(72);
--   select * from public.station_delta_baseline('meter-01');   -- should be within about half a dB of the first

-- ===== PART 5: give the disk space back (once, after Part 4) ===============================================
-- Deleting rows frees space inside the table but does not shrink the files Supabase counts. Run this ALONE (it cannot
-- share a run with other statements), at a quiet moment: it locks noise_logs for a few seconds to a minute. The Pis
-- keep their readings and retry meanwhile.
--   vacuum full public.noise_logs;
--   analyze public.noise_logs;

-- ===== PART 6: run it automatically ======================================================================
-- Needs the pg_cron extension: Dashboard > Database > Extensions > pg_cron > enable. Times are UTC.
do $do$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('noise-rollup', '7 * * * *',  'select public.rollup_noise_hourly()');
    perform cron.schedule('noise-prune',  '15 9 * * *', 'select public.prune_noise_logs(72)');
    raise notice 'Scheduled: hourly rollup at minute 7, trimming daily at 09:15 UTC (3:15 am in Denver in summer).';
  else
    raise notice 'pg_cron is not enabled yet. Enable it in Dashboard > Database > Extensions, then run this block again.';
  end if;
end
$do$;

-- ===== PART 7: checks (read-only) =========================================================================
-- Are the jobs there, and have they run?
--   select jobname, schedule, active from cron.job;
--   select j.jobname, d.status, d.return_message, d.start_time
--   from cron.job_run_details d join cron.job j on j.jobid = d.jobid
--   order by d.start_time desc limit 10;
-- What the summaries look like (readings should be close to 720 an hour for a station that was up all hour):
--   select station_id, min(hour_start) as first_hour, max(hour_start) as last_hour, count(*) as hours, round(avg(readings)) as avg_readings
--   from public.noise_hourly group by 1 order by 1;
-- What is in the table now, and how big is the database?
--   select (event_class is not null or is_exceedance is true or dba >= 85) as is_event, count(*) from public.noise_logs group by 1;
--   select pg_size_pretty(pg_database_size(current_database())) as database_size, pg_size_pretty(pg_total_relation_size('public.noise_logs')) as noise_logs_size;

-- To stop the automatic jobs:  select cron.unschedule('noise-rollup');  select cron.unschedule('noise-prune');
"""
# ---- split into three files, so that pasting a whole file is always safe -------------------------------------------
def between(a, b=None): return FILE[FILE.index(a): FILE.index(b) if b else len(FILE)]
P1_3 = between("-- ===== PART 1", "-- ===== PART 4")
P5   = between("-- ===== PART 5", "-- ===== PART 6")
P6   = between("-- ===== PART 6", "-- ===== PART 7")
P7   = between("-- ===== PART 7")
P0_0C = between("-- ===== PART 0 (read-only)", "-- ===== PART 1")
STEPS = """-- ===== PART 4: first run (once). Run these one at a time, in order, in a fresh editor tab each time ==================
-- Copy a statement WITHOUT the leading "--" and press Run. The editor shows only the last result of a run, which is why
-- these are separate. Do them in this order: once routine readings are gone their hours cannot be summarized any more.
--
-- Step 1 (optional, recommended): remove the duplicate index.
--   drop index if exists public.idx_noise_logs_station_timestamp;
-- Step 2: summarize every hour of history still in the table, including the delta histograms.
--   select public.rollup_noise_hourly(24 * 400);
-- Step 3: note the typical-delta numbers before trimming.
--   select * from public.station_delta_baseline('meter-01');
-- Step 4: trim. If it returns 200000, run it again until it returns 0.
--   select public.prune_noise_logs(72);
-- Step 5: the typical-delta numbers again. They should match Step 3 to within about half a dB.
--   select * from public.station_delta_baseline('meter-01');

"""
P5 = P5.replace("--   vacuum full public.noise_logs;\n--   analyze public.noise_logs;", "--   vacuum full analyze public.noise_logs;").replace("-- ===== PART 5: give the disk space back (once, after Part 4)", "-- ===== PART 5: give the disk space back (once, after Part 4 is done)")
MAIN_HEAD = """-- Data retention for noise_logs: SETUP. You can paste this WHOLE file into the Supabase SQL editor and run it once.
-- Parts 1 to 3 only create things (the summary table and three functions) and are safe to run again. Parts 4, 5 and 7 are
-- commented-out steps to run one at a time. Nothing in this file deletes or schedules anything by itself.
--
-- The three files, in the order you use them:
--   noise_logs_retention_checks.sql    read-only questions (size, indexes, event rate). Run one query at a time. Already done.
--   noise_logs_retention.sql           this file: paste whole and run once, then do Parts 4 and 5 one step at a time.
--   noise_logs_retention_schedule.sql  makes the summary and the trimming run by themselves. Run it LAST, after Part 5.
--
"""
head_lines = FILE[:FILE.index("-- ===== PART 0 (read-only)")]
about = head_lines[head_lines.index("-- What it does"):]
MAIN = MAIN_HEAD + about + P1_3 + STEPS + P5 + "-- ===== PART 6 is its own file: noise_logs_retention_schedule.sql. Run it after Part 5. ===========================\n\n" + P7
CHECKS = """-- Data retention: READ-ONLY CHECKS. Nothing here changes data. The editor shows only the last result of a run, so highlight
-- and run one query at a time (Part 0 is one query; Part 0b has four; Part 0c has one, plus a commented export).
--
""" + P0_0C
SCHEDULE = """-- Data retention: SCHEDULE. Run this LAST, after the first run and the space reclaim (Parts 4 and 5 of noise_logs_retention.sql).
-- If the nightly trim started before the first-run backfill, the history older than 36 hours would never be summarized.
-- It is safe to run again: jobs are replaced by name.
--
""" + P6
open("/MHNP/src/noise_logs_retention.sql", "w").write(MAIN)
open("/MHNP/src/noise_logs_retention_checks.sql", "w").write(CHECKS)
open("/MHNP/src/noise_logs_retention_schedule.sql", "w").write(SCHEDULE)
# (the single-file version is no longer written)
open("/MHNP/tests/sql/stmts2.py", "w").write(f"ROLLUP_STMT = {ROLLUP_STMT!r}\nBASELINE_HYBRID = {BASELINE_HYBRID!r}\nBASELINE_LEGACY = {BASELINE_LEGACY!r}\nPRUNE_STMT = {PRUNE_STMT!r}\n")
print(len(FILE), "characters written")
