-- BURST CACHE: the bursts chart's numbers, worked out once an hour so the page never runs the heavy query.
--
-- WHY (Nov 22 2026): "How much of the noise comes in bursts" on Noise at Night asked research_hourly() for 14 days of hours.
-- Through the API that takes about 1.6 to 2.1 seconds (pg_stat_statements), and Supabase stops any public request after
-- 3 seconds. When the page also asked for burst_facts() at the same moment, research_hourly timed out ("canceling statement
-- due to statement timeout") and the chart disappeared. The site now asks for them one at a time with a retry (site PR #110),
-- but that only buys a little room, and more monitors or a busy moment would push it over again.
--
-- WHAT IT DOES (same answers, from two small tables):
--   burst_hourly_cache   for every monitor with minute data in the last 15 days: each hour's coverage and Intermittency
--                        Ratio (ir_a), straight from research_hourly(), so the same rules apply (sirens and wind/rain minutes
--                        left out).
--   burst_facts_cache    burst_facts() for the last 14 days, night and day, per monitor.
--   burst_cache_refresh() fills both; the 'burst-cache' job runs it at 17 past every hour (after the weather jobs at 12).
--   burst_night_cache    (Nov 22 2026, late) one typical night, 10 PM to 7 AM, in 5-minute bins, for the chart that leads
--                        the card. The candidates are the last 14 complete nights (all 9 hours, at least 513 of 540 minutes,
--                        nothing set aside for wind or rain); the typical one has the middle number of extremely loud
--                        vehicles (sirens left out; the upper middle when the count is even, ties go to the earlier
--                        night), so it is neither the worst nor the best. Each row is one bin: its loudest dBA (lamax) and
--                        dBC (lcmax, the same sound with the deep rumble included), how many extremely loud vehicles were
--                        counted in it and how many of those had a rumble (LF or A_LF). Every row also carries the night's
--                        totals (night_loud, night_rumbles), rumble_gap (minute by minute: the rumbles' median loudest dBC
--                        minus that of minutes with an ordinary vehicle going by; 5-minute bins understate it, since the
--                        ordinary bins catch the loudest truck or bus in each 5 minutes) and the candidates' count and fewest (nights, min_loud), so the
--                        page can say "35 ... the middle of the last 14 nights. Every one of them had at least 23."
--                        It replaced burst_night_hour_cache (one 2 AM hour), which this file drops: one hour at 2 AM held
--                        only 0 to 5 counted vehicles, too few to tell them from ordinary traffic.
--                        (Nov 23 2026) Two typical nights now, one per `kind`: 'weekday' (Sunday to Thursday nights) and
--                        'weekend' (Friday and Saturday nights), each picked the same way from its own complete nights in
--                        the window. On weeknights most counted vehicles came between 6 and 7 AM, with the morning commute;
--                        on weekend nights they came through the small hours. One night could only show one of those.
-- The page reads the tables (a few milliseconds) and goes back to the functions only if the tables are missing or more
-- than 3 hours old. research_hourly() and burst_facts() are unchanged and still serve the data downloads.
--
-- RUN: paste this whole file into the Supabase SQL editor and run it once. Safe to run again: the tables and policies are
-- made only if missing, the job is scheduled only if no job with this name exists, and the refresh replaces what it holds.
-- The last line fills the tables straight away (about 1 to 2 seconds per monitor). Then merge the site change.
-- Nov 23 2026 (weekday/weekend): the site change goes FIRST this time; it reads both the old rows and the new ones.
-- NEEDS: research_data.sql (research_hourly), burst_facts.sql, research_set_asides.sql, api_grants.sql
-- (grant_api_access), and the pg_cron extension.

-- ===== the two tables ======================================================================================================
create table if not exists public.burst_hourly_cache (
  station_id   text        not null,
  hour_start   timestamptz not null,
  coverage     real,                                   -- share of the hour's readings that arrived (1 = all)
  ir_a         real,                                   -- Intermittency Ratio, dBA, percent
  computed_at  timestamptz not null default now(),
  primary key (station_id, hour_start)
);
-- added Nov 22 2026 for picking the night hour (safe to run again)
alter table public.burst_hourly_cache add column if not exists minutes int;
alter table public.burst_hourly_cache add column if not exists lamax real;
alter table public.burst_hourly_cache add column if not exists siren_minutes int;
alter table public.burst_hourly_cache add column if not exists weather_minutes int;
alter table public.burst_hourly_cache enable row level security;
select public.grant_api_access('public.burst_hourly_cache', '{select}');
drop policy if exists "public can read burst hourly cache" on public.burst_hourly_cache;
create policy "public can read burst hourly cache" on public.burst_hourly_cache for select to anon, authenticated using (true);

create table if not exists public.burst_facts_cache (
  station_id   text        not null,
  period       text        not null,                   -- 'night' (midnight to 5 AM) or 'day' (7 AM to 7 PM), as burst_facts()
  hours        bigint,
  quiet_dba    numeric,
  peak_dba     numeric,
  burst_min    numeric,
  burst_pct    numeric,
  computed_at  timestamptz not null default now(),
  primary key (station_id, period)
);
alter table public.burst_facts_cache enable row level security;
select public.grant_api_access('public.burst_facts_cache', '{select}');
drop policy if exists "public can read burst facts cache" on public.burst_facts_cache;
create policy "public can read burst facts cache" on public.burst_facts_cache for select to anon, authenticated using (true);

create table if not exists public.burst_night_cache (
  station_id    text        not null,
  night_start   timestamptz not null,                  -- 10 PM station time on the night shown
  nights        int,                                   -- complete nights the typical one was picked from
  min_loud      int,                                   -- the fewest extremely loud vehicles on any of them
  night_loud    int,                                   -- extremely loud vehicles on the night shown (no sirens)
  night_rumbles int,                                   -- how many of those had a deep rumble (LF or A_LF)
  rumble_gap    real,                                  -- dB: the rumbles' typical loudest dBC over ordinary traffic's, minute by minute
  bin_start     timestamptz not null,                  -- the 5-minute bin
  lamax         real,                                  -- loudest moment in the bin, dBA
  lcmax         real,                                  -- loudest moment in the bin, dBC
  loud_events   int         not null default 0,        -- extremely loud vehicles counted in the bin
  rumbles       int         not null default 0,        -- of those, with a deep rumble
  computed_at   timestamptz not null default now(),
  primary key (station_id, bin_start)
);
-- added later on Nov 22 2026 (safe to run again): sirens heard in the bin (left out of every count, marked on the chart), and
-- how many of the night's counted vehicles reached 60 dBA at the monitor (over 45 dBA in a bedroom with a window open, the WHO's line)
alter table public.burst_night_cache add column if not exists sirens int not null default 0;
alter table public.burst_night_cache add column if not exists night_over60 int;
-- added Nov 23 2026 (safe to run again): which typical night the row belongs to, 'weekday' or 'weekend', and the key now
-- includes it (dropped and made again on every run of this file; the table holds a few hundred rows)
alter table public.burst_night_cache add column if not exists kind text not null default 'weekday';
alter table public.burst_night_cache drop constraint if exists burst_night_cache_pkey;
alter table public.burst_night_cache add primary key (station_id, kind, bin_start);
alter table public.burst_night_cache enable row level security;
select public.grant_api_access('public.burst_night_cache', '{select}');
drop policy if exists "public can read burst night cache" on public.burst_night_cache;
create policy "public can read burst night cache" on public.burst_night_cache for select to anon, authenticated using (true);

-- the one-hour version it replaced (Nov 22 2026); the site stopped reading it in the same change
drop table if exists public.burst_night_hour_cache;

-- ===== the refresh =========================================================================================================
-- Every monitor with minute data in the last p_days days. Each monitor is replaced in one go, so a reader never sees half.
create or replace function public.burst_cache_refresh(p_days int default 15)
returns text
language plpgsql
set search_path = public
as $fn$
declare
  st     text;
  n_st   int := 0;
  n_hr   int := 0;
  k      int;
  kd     text;
  t_to   timestamptz := now();
  t_from timestamptz := now() - make_interval(days => p_days);
begin
  for st in select distinct m.station_id from public.noise_minute m where m.minute_start >= t_from order by 1 loop
    delete from public.burst_hourly_cache c where c.station_id = st;
    insert into public.burst_hourly_cache (station_id, hour_start, coverage, ir_a, minutes, lamax, siren_minutes, weather_minutes, computed_at)
    select st, r.hour_start, r.coverage, r.ir_a, r.minutes, r.lamax, r.siren_minutes, r.weather_minutes, t_to
    from public.research_hourly(st, t_from, t_to) r;
    get diagnostics k = row_count;
    n_hr := n_hr + k;

    delete from public.burst_facts_cache c where c.station_id = st;
    insert into public.burst_facts_cache (station_id, period, hours, quiet_dba, peak_dba, burst_min, burst_pct, computed_at)
    select st, f.period, f.hours, f.quiet_dba, f.peak_dba, f.burst_min, f.burst_pct, t_to
    from public.burst_facts(st, t_to - interval '14 days', t_to, 'America/Denver') f;
    -- one typical weeknight and one typical weekend night of the last 14 complete ones (see the top of this file), in 5-minute bins
    delete from public.burst_night_cache c where c.station_id = st;
    foreach kd in array array['weekday', 'weekend'] loop
    insert into public.burst_night_cache (station_id, kind, night_start, nights, min_loud, night_loud, night_rumbles, rumble_gap, night_over60,
                                          bin_start, lamax, lcmax, loud_events, rumbles, sirens, computed_at)
    with hrs as (
      select ((c.hour_start at time zone 'America/Denver') - interval '7 hours')::date as night, c.minutes, c.weather_minutes
      from public.burst_hourly_cache c
      where c.station_id = st
        and (extract(hour from c.hour_start at time zone 'America/Denver') >= 22 or extract(hour from c.hour_start at time zone 'America/Denver') < 7)
    ),
    nts as (
      select h.night, ((h.night + time '22:00') at time zone 'America/Denver') as t0
      from hrs h group by h.night
      having count(*) = 9 and sum(coalesce(h.minutes, 0)) >= 513 and sum(coalesce(h.weather_minutes, 0)) = 0
         and (extract(isodow from h.night) in (5, 6)) = (kd = 'weekend')   -- Friday and Saturday nights are the weekend
    ),
    cnt as (
      select n.t0,
             (select count(*) from public.noise_logs l
               where l.station_id = st and l.event_class in ('A', 'A_LF', 'LF') and l.is_siren is not true
                 and l."timestamp" >= n.t0 and l."timestamp" < n.t0 + interval '9 hours') as loud
      from nts n
      where n.t0 >= t_to - interval '15 days' and n.t0 + interval '9 hours' <= t_to
    ),
    cand as (select cnt.t0, cnt.loud, row_number() over (order by cnt.loud, cnt.t0) as rk, count(*) over () as nn, min(cnt.loud) over () as mn from cnt),
    pick as (select cand.t0, cand.loud, cand.nn, cand.mn from cand where cand.rk = cand.nn / 2 + 1),
    ev as (
      select floor(extract(epoch from l."timestamp" - p.t0) / 300)::int as bn, count(*) as nk,
             count(*) filter (where l.event_class in ('LF', 'A_LF')) as nr,
             count(*) filter (where coalesce(l.peak_dba, l.dba) >= 60) as n60
      from pick p join public.noise_logs l on l.station_id = st and l.event_class in ('A', 'A_LF', 'LF') and l.is_siren is not true
        and l."timestamp" >= p.t0 and l."timestamp" < p.t0 + interval '9 hours'
      group by 1
    ),
    sr as (
      select floor(extract(epoch from l."timestamp" - p.t0) / 300)::int as bn, count(*) as ns
      from pick p join public.noise_logs l on l.station_id = st and l.is_siren is true
        and l."timestamp" >= p.t0 and l."timestamp" < p.t0 + interval '9 hours'
      group by 1
    ),
    mm as (   -- minute by minute: does the minute hold a counted rumble, a counted vehicle at all?
      select m.lcmax, m.lamax,
             exists (select 1 from public.noise_logs l where l.station_id = st and l.event_class in ('LF', 'A_LF') and l.is_siren is not true
                       and l."timestamp" >= m.minute_start and l."timestamp" < m.minute_start + interval '1 minute') as rumble,
             exists (select 1 from public.noise_logs l where l.station_id = st and l.event_class in ('A', 'A_LF', 'LF') and l.is_siren is not true
                       and l."timestamp" >= m.minute_start and l."timestamp" < m.minute_start + interval '1 minute') as counted
      from pick p join public.noise_minute m on m.station_id = st and m.minute_start >= p.t0 and m.minute_start < p.t0 + interval '9 hours'
      where m.lcmax is not null
    ),
    gap as (   -- the rumbles' median loudest dBC minus that of minutes with an ordinary vehicle going by (60 dBA or more, nothing counted)
      select (percentile_cont(0.5) within group (order by mm.lcmax) filter (where mm.rumble))
           - (percentile_cont(0.5) within group (order by mm.lcmax) filter (where not mm.counted and mm.lamax >= 60)) as g
      from mm
    ),
    bins as (
      select floor(extract(epoch from m.minute_start - p.t0) / 300)::int as bn, max(m.lamax) as la, max(m.lcmax) as lc
      from pick p join public.noise_minute m on m.station_id = st and m.minute_start >= p.t0 and m.minute_start < p.t0 + interval '9 hours'
      group by 1
    )
    select st, kd, p.t0, p.nn::int, p.mn::int, p.loud::int, (select coalesce(sum(ev.nr), 0) from ev)::int, (select gap.g from gap)::real,
           (select coalesce(sum(ev.n60), 0) from ev)::int,
           p.t0 + make_interval(mins => bins.bn * 5), bins.la, bins.lc, coalesce(ev.nk, 0)::int, coalesce(ev.nr, 0)::int,
           coalesce(sr.ns, 0)::int, t_to
    from pick p cross join bins left join ev on ev.bn = bins.bn left join sr on sr.bn = bins.bn;
    end loop;

    n_st := n_st + 1;
  end loop;
  -- monitors with no minute data in the window keep nothing
  delete from public.burst_hourly_cache c where c.computed_at < t_to;
  delete from public.burst_facts_cache c where c.computed_at < t_to;
  delete from public.burst_night_cache c where c.computed_at < t_to;
  return format('bursts cache: %s monitors, %s hours', n_st, n_hr);
end
$fn$;
revoke all on function public.burst_cache_refresh(int) from public, anon, authenticated;

-- ===== the hourly job ======================================================================================================
select cron.schedule('burst-cache', '17 * * * *', 'select public.burst_cache_refresh()')
where not exists (select 1 from cron.job where jobname = 'burst-cache');
-- check it:  select jobname, schedule, command, active from cron.job where jobname = 'burst-cache';
-- stop it:   select cron.unschedule('burst-cache');   (the page then falls back to the slow query once the tables are 3 hours old)

-- ===== fill it now =========================================================================================================
select public.burst_cache_refresh();
