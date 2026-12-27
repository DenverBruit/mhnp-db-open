-- Data retention for noise_logs: SETUP. You can paste this WHOLE file into the Supabase SQL editor and run it once.
-- Parts 1 to 3 only create things (the summary table and three functions) and are safe to run again. Parts 4, 5 and 7 are
-- commented-out steps to run one at a time. Nothing in this file deletes or schedules anything by itself.
--
-- The three files, in the order you use them:
--   noise_logs_retention_checks.sql    read-only questions (size, indexes, event rate). Run one query at a time. Already done.
--   noise_logs_retention.sql           this file: paste whole and run once, then do Parts 4 and 5 one step at a time.
--   noise_logs_retention_schedule.sql  makes the summary and the trimming run by themselves. Run it LAST, after Part 5.
--
-- What it does
--   * Every flagged event (any event_class, including sirens) is kept forever.
--   * The routine readings each Pi sends every 15 seconds (about 5,800 rows a day per station; 17,000 when it was every 5 s) are only needed for the
--     live display, so they are trimmed to the last N hours (72 by default, never less than 48).
--   * Before anything is removed, each hour is summarized into noise_hourly: readings received, the hour's average
--     (from the minute summaries) and maximum level, event counts, and a small histogram of delta (dBC minus dBA) for ordinary readings. That is about
--     350 bytes an hour (roughly 3.5 MB a year per station). It keeps the proof that a station was running even when
--     it logged no events, the date it started, and the "typical delta" line on the charts with its full 14-day window.
--   * Old rows from before the event_class column existed, with a dBA at or above the threshold, are treated as events
--     and kept.
--
-- The delta histogram covers ordinary readings from 55 up to 85 dBA, the same band the site uses for the typical-delta line,
-- in 1 dB steps from -5 to 30. If you ever change the site's dBA threshold, tell me: summaries already written cannot be
-- re-binned. Until then the function quietly falls back to the readings that are still in the table.
--
-- Nov 15 2026 CHANGE: "ordinary readings" now really leaves out flagged events. Before, the delta histograms and the
-- typical-delta function counted every logged reading from 55 up to 85 dBA, which included the intense rumbles themselves
-- (an event_class of LF is below 85 dBA), so "everyday sound" on the site contained the rumbles it is compared with. Now
-- it is a separate group: readings that were not flagged. On meter-01 that moved the typical gap from about +8.2 to
-- +7.7 dB and the 90th percentile from +15.9 to +13.2 dB. Summaries written before the change still count the events:
-- PART 8 (one time) takes them out. Never run rollup_noise_hourly with a long window after routine readings have been
-- trimmed: hours whose routine readings are gone would be rewritten without them.
--
-- Dec 27 2026 CHANGE: prune_noise_logs() now ends with REINDEX TABLE public.noise_logs (see the note inside the function). Without it the
--   indexes swelled to six times the data between nightly trims. To install: paste this whole file and press Run (safe on a live
--   database); the 02:15 Denver run then rebuilds the indexes by itself. The cron job (noise-prune) does not change.
--
-- Dec 21 2026 CHANGE: leq_dba and leq_dbc now come from the minute summaries (noise_minute), which average every
-- quarter-second reading. Before, they averaged the rows in noise_logs: one spot reading every 15 seconds PLUS one extra row
-- for each loud event, holding its peak. That counted a peak lasting a moment as if it lasted 15 seconds, so the hourly
-- average came out about 4 dB too high in a typical hour and up to 17 dB in the worst one. An hour with fewer than 45 minutes
-- of minute summaries now has no average (null) rather than a doubtful one. Readings, events, sirens, maximums and the delta
-- histogram are unchanged. The day-night averages (noise_daily, monthly_stats) always used the minute summaries.
--   To install: paste this whole file and press Run (safe on a live database). The hourly job then corrects the last 36 hours
--   by itself. Older hours keep their old averages: treat leq_* for Dec 21 2026 or earlier as possibly too high.
--   Needs noise_minute (research_data.sql) before the first rollup runs.
--
-- Free-tier facts (Supabase pricing page, checked October 2026): 500 MB database per project, no automatic backups, and
-- writes are refused once the database is full. Pis keep unsent events in their own SQLite file and retry, so a full database
-- delays events rather than losing them, but it should not be allowed to happen.

-- ===== PART 1: the hourly summary table and the function that fills it ======================================
create table if not exists public.noise_hourly (
  station_id text        not null,
  hour_start timestamptz not null,           -- start of the UTC hour
  readings   integer     not null,           -- rows received in the hour (about 240 when a station reports every 15 s, 720 under the old 5 s rhythm)
  events     integer     not null default 0, -- flagged events, sirens not counted
  sirens     integer     not null default 0,
  leq_dba    real,                           -- the hour's true average dBA, from noise_minute; null with under 45 minutes of data
  leq_dbc    real,
  max_dba    real,
  max_dbc    real,
  primary key (station_id, hour_start)
);
-- Also safe on a table made by an earlier version of this file:
alter table public.noise_hourly add column if not exists delta_hist jsonb not null default '{}'::jsonb;  -- {"delta in dB": count}
-- Nov 15 2026: true once the histogram leaves out flagged events (see PART 8 for the history written before this).
alter table public.noise_hourly add column if not exists delta_hist_clean boolean not null default false;
comment on table public.noise_hourly is 'One row per station per UTC hour, written by rollup_noise_hourly(). Kept forever, and tiny.';
comment on column public.noise_hourly.leq_dba is 'Hourly average (LAeq) from noise_minute; null with under 45 minutes of data. Hours on Dec 21 2026 or earlier may still be averaged from spot readings plus event peaks, which runs too high.';
comment on column public.noise_hourly.leq_dbc is 'Hourly average (LCeq) from noise_minute; same rules and same warning as leq_dba.';
comment on column public.noise_hourly.delta_hist is 'Counts of ordinary readings (55 to 85 dBA, no sirens, no flagged events) by whole-dB delta, clipped to -5..30.';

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
  with rows_in_window as (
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
           max(dba) as max_dba,
           max(dbc) as max_dbc
    from rows_in_window
    group by station_id, hour_start
  ),
  levels as (   -- the hour's true average, from the minute summaries (every quarter-second reading); see the Dec 21 2026 note
    select h.station_id, h.hour_start,
           (10 * log(sum(m.n * power(10::double precision, m.laeq / 10.0)) / sum(m.n)))::real as leq_dba,
           (10 * log(sum(case when m.lceq is not null then m.n * power(10::double precision, m.lceq / 10.0) end)
                     / sum(case when m.lceq is not null then m.n end)))::real as leq_dbc
    from hourly h
    join public.noise_minute m on m.station_id = h.station_id
                              and m.minute_start >= h.hour_start and m.minute_start < h.hour_start + interval '1 hour'
    where m.laeq is not null and m.n > 0
    group by h.station_id, h.hour_start
    having count(*) >= 45
  ),
  bins as (
    select station_id, hour_start, least(30, greatest(-5, floor(delta)))::int as bin, count(*) as cnt
    from rows_in_window
    where is_siren is not true and event_class is null and delta is not null and dba >= 55 and dba < 85
    group by station_id, hour_start, bin
  ),
  hist as (
    select station_id, hour_start, jsonb_object_agg(bin::text, cnt) as delta_hist
    from bins
    group by station_id, hour_start
  )
  insert into public.noise_hourly (station_id, hour_start, readings, events, sirens, leq_dba, leq_dbc, max_dba, max_dbc, delta_hist, delta_hist_clean)
  select h.station_id, h.hour_start, h.readings, h.events, h.sirens, v.leq_dba, v.leq_dbc, h.max_dba, h.max_dbc,
         coalesce(x.delta_hist, '{}'::jsonb), true
  from hourly h
  left join hist x on x.station_id = h.station_id and x.hour_start = h.hour_start
  left join levels v on v.station_id = h.station_id and v.hour_start = h.hour_start
  where true
  on conflict (station_id, hour_start) do update
    set readings = excluded.readings, events = excluded.events, sirens = excluded.sirens,
        leq_dba = excluded.leq_dba, leq_dbc = excluded.leq_dbc, max_dba = excluded.max_dba, max_dbc = excluded.max_dbc,
        delta_hist = excluded.delta_hist, delta_hist_clean = true;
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
    with recent as (
      select least(30, greatest(-5, floor(d.delta)))::int as bin, count(*) as cnt
      from public.noise_logs d
      where d.station_id = p_station
        and d.is_siren is not true
        and d.delta is not null
        and d.dba >= p_min_dba
        and d.dba <  p_max_dba
        and d.event_class is null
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
    from cum;
  else
    return query
    select count(*),
           (percentile_cont(0.5) within group (order by d.delta))::real,
           (percentile_cont(0.9) within group (order by d.delta))::real,
           (avg((d.delta > p_rule)::int))::real
    from public.noise_logs d
    where d.station_id = p_station
      and d.is_siren is not true
      and d.delta is not null
      and d.dba >= p_min_dba
      and d.dba <  p_max_dba
      and d.event_class is null
      and d."timestamp" >= now() - make_interval(days => least(greatest(p_days, 1), 90));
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
  delete from public.noise_logs
  where ctid in (
    select ctid from public.noise_logs
    where event_class is null
      and is_exceedance is not true
      and (dba is null or dba < p_legacy_dba)
      and "timestamp" < now() - make_interval(hours => greatest(p_keep_hours, 48))
    limit p_batch
  );
  get diagnostics n = row_count;
  -- Dec 27 2026: rebuild the table's indexes after trimming. The trim leaves a few kept rows (events) scattered through old index
  -- pages, and new rows only ever go at the end, so those pages are never reused: on Dec 27 the indexes were 136 MB for 23 MB of
  -- data (reindex_noise_logs.sql took them to 13 MB). This takes a few seconds on a table of about 36 MB; writes to noise_logs wait
  -- until the job ends. The rows this very call just deleted still sit in the new indexes until autovacuum clears them, and the
  -- next night's rebuild drops them.
  reindex table public.noise_logs;
  return n;
end
$fn$;

-- One-time repair for summaries written before Nov 15 2026 (see PART 8): subtracts each hour's flagged events from its
-- delta histogram, once (delta_hist_clean marks the hours already done, so running it again changes nothing).
create or replace function public.backfill_hist_without_events()
returns bigint
language plpgsql
set search_path = public
as $fn$
declare n bigint;
begin
  with ev as (
    select r.station_id,
           date_trunc('hour', r."timestamp" at time zone 'UTC') at time zone 'UTC' as hour_start,
           least(30, greatest(-5, floor(r.delta)))::int as bin, count(*) as cnt
    from public.noise_logs r
    where r.event_class is not null and r.is_siren is not true and r.delta is not null and r.dba >= 55 and r.dba < 85
    group by 1, 2, 3
  ),
  fixed as (
    select h.station_id, h.hour_start,
           coalesce((select jsonb_object_agg(t.k, t.v)
                     from (select e.key as k, greatest(0, (e.value)::bigint - coalesce(x.cnt, 0)) as v
                           from jsonb_each_text(h.delta_hist) e
                           left join ev x on x.station_id = h.station_id and x.hour_start = h.hour_start and x.bin = (e.key)::int) t
                     where t.v > 0), '{}'::jsonb) as hist
    from public.noise_hourly h
    where h.delta_hist_clean is not true
  )
  update public.noise_hourly as h
  set delta_hist = f.hist, delta_hist_clean = true
  from fixed f
  where f.station_id = h.station_id and f.hour_start = h.hour_start;
  get diagnostics n = row_count;
  return n;
end
$fn$;

-- The public key must not be able to run the maintenance functions through the REST API.
revoke all on function public.rollup_noise_hourly(int) from public, anon, authenticated;
revoke all on function public.prune_noise_logs(int, int, real) from public, anon, authenticated;
revoke all on function public.backfill_hist_without_events() from public, anon, authenticated;

-- ===== PART 4: first run (once). Run these one at a time, in order, in a fresh editor tab each time ==================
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

-- ===== PART 5: give the disk space back (once, after Part 4 is done) ===============================================
-- Deleting rows frees space inside the table but does not shrink the files Supabase counts. Run this ALONE (it cannot
-- share a run with other statements), at a quiet moment: it locks noise_logs for a few seconds to a minute. The Pis
-- keep their readings and retry meanwhile.
--   vacuum full analyze public.noise_logs;

-- ===== PART 6 is its own file: noise_logs_retention_schedule.sql. Run it after Part 5. ===========================

-- ===== PART 7: checks (read-only) =========================================================================
-- Are the jobs there, and have they run?
--   select jobname, schedule, active from cron.job;
--   select j.jobname, d.status, d.return_message, d.start_time
--   from cron.job_run_details d join cron.job j on j.jobid = d.jobid
--   order by d.start_time desc limit 10;
-- What the summaries look like (readings should be close to 240 an hour for a station that was up all hour; older hours show about 720):
--   select station_id, min(hour_start) as first_hour, max(hour_start) as last_hour, count(*) as hours, round(avg(readings)) as avg_readings
--   from public.noise_hourly group by 1 order by 1;
-- What is in the table now, and how big is the database?
--   select (event_class is not null or is_exceedance is true or dba >= 85) as is_event, count(*) from public.noise_logs group by 1;
--   select pg_size_pretty(pg_database_size(current_database())) as database_size, pg_size_pretty(pg_total_relation_size('public.noise_logs')) as noise_logs_size;

-- To stop the automatic jobs:  select cron.unschedule('noise-rollup');  select cron.unschedule('noise-prune');

-- ===== PART 8: ONE TIME (Nov 15 2026): take flagged events out of the history you already have ====================
-- Run after the rest of this file has been pasted and run once (that adds the delta_hist_clean column and the new functions).
-- Run these one at a time. Copy a statement WITHOUT the leading "--" and press Run.
-- Step 1: the numbers now (they still count the events in the older hours).
--   select * from public.station_delta_baseline('meter-01');
-- Step 2: repair every hour that is not yet marked clean. It returns how many hours it changed; run it again and it returns 0.
--   select public.backfill_hist_without_events();
-- Step 3: the numbers again. Expect the typical gap to drop by about half a dB and the 90th percentile by about 2.5 dB (meter-01 preview: +8.2 -> +7.7, +15.9 -> +13.2).
--   select * from public.station_delta_baseline('meter-01');
-- Step 4 (read-only): every hour should now be marked clean (hours with no summary rows do not matter).
--   select delta_hist_clean, count(*) from public.noise_hourly group by 1;
