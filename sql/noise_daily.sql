-- One row per monitor per Denver day: noise_daily, the data behind the meter panel's long-term view ("See every week since it
-- went live", site PR #157). Kept forever and tiny (about 64 kB for meter-01's first two months).
--
-- WHAT TO RUN, AND IN WHAT ORDER: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again.
-- Run it AFTER noise_logs_retention.sql (noise_hourly), the minute summaries (noise_minute) and speedup.sql (weather_aside).
-- When several parts change: database (this file), then meters (nothing changes there), then the website.
-- Applied live on Nov 26 2026 (in three steps that day: the table, then the wind/rain rule, then the uptime fix); this file is
-- the end state, written afterwards from the live definitions. Dec 6 2026: the year-view columns were added (see below).
--
-- What each day holds (Denver local days, so a daylight-saving day has 23 or 25 hours):
--   events / events_by_hour   extremely loud vehicles, sirens left out and hours set aside for wind or rain left out (any
--                             15-minute slot in weather_aside), so they match the 14-day charts and Key Findings; events_by_hour
--                             splits them by local clock hour (index 0 = midnight to 1 AM)
--   events_set_aside / hours_set_aside   what the wind/rain rule left out
--   uptime                    share of the day the monitor was reporting, 0 to 1: minutes with a minute summary over the day's
--                             minutes; before minute summaries began (and on their first, partial day) hours with readings
--                             in noise_hourly. For today: of the time so far. The site's rates are per day running, so a
--                             week offline shows as a gap, never as a quiet week.
--   leq_dba / leq_dbc / max_dba / max_dbc / la50 / la90   the day's energy average, loudest reading and typical (median of
--                             the minute L50s) and background (median of the minute L90s) levels
--   Added Dec 6 2026, so a year of history keeps what full-year figures need (the minute summaries and routine readings
--   behind them may be trimmed one day, and these can't be rebuilt after that):
--   events_a / events_a_lf / events_lf   the day's counted vehicles by kind, same rule as events: 'A' intense roar only,
--                             'A_LF' roar and rumble, 'LF' rumble only (so roars = A + A_LF, rumbles = A_LF + LF)
--   rumbles_by_hour           counted vehicles with a rumble (A_LF or LF) per local clock hour, like events_by_hour, so night
--                             figures can be split too
--   ld_dba / ln_dba / ldn_dba  the day-night average (DNL, the measure behind HUD's and the FAA's 65 dB lines) for the calendar
--                             day: daytime 7 AM to 10 PM, night midnight to 7 AM and 10 PM to midnight with 10 dB added; minutes
--                             in a 15-minute slot set aside for wind or rain are left out
--   lc_day / lc_night / lcdn   the same in dBC (no agency uses it; it shows the rumble)
--   ld_minutes / ln_minutes   how many minutes went into the daytime and night averages (a full day is 900 and 540; a
--                             daylight-saving day has 60 more or fewer), so a yearly figure can leave out thin days
--   daily_traffic             stations.daily_traffic when the day was last refreshed: the vehicles-a-day figure behind
--                             "1 in N", kept so a later traffic count doesn't silently change old days
-- refresh_noise_daily(n) rebuilds the last n days plus today; the 'noise-daily' job runs it every hour at 27 past (after
-- noise-rollup at 7 past). Run  select public.refresh_noise_daily(400);  once to fill in everything from the start.

create table if not exists public.noise_daily (
  station_id      text     not null,
  day             date     not null,
  day_minutes     smallint not null,
  minutes_online  smallint,
  hours_with_data smallint not null default 0,
  uptime          real,
  events          integer  not null default 0,
  sirens          integer  not null default 0,
  leq_dba         real,
  leq_dbc         real,
  max_dba         real,
  max_dbc         real,
  la50            real,
  la90            real,
  events_by_hour  smallint[] not null default array_fill(0::smallint, array[24]),
  updated_at      timestamptz not null default now(),
  primary key (station_id, day)
);
alter table public.noise_daily add column if not exists hours_set_aside  smallint not null default 0;
alter table public.noise_daily add column if not exists events_set_aside integer  not null default 0;
-- Dec 6 2026: what full-year figures need (see the list at the top)
alter table public.noise_daily add column if not exists events_a        integer  not null default 0;
alter table public.noise_daily add column if not exists events_a_lf     integer  not null default 0;
alter table public.noise_daily add column if not exists events_lf       integer  not null default 0;
alter table public.noise_daily add column if not exists rumbles_by_hour smallint[] not null default array_fill(0::smallint, array[24]);
alter table public.noise_daily add column if not exists ld_dba     real;
alter table public.noise_daily add column if not exists ln_dba     real;
alter table public.noise_daily add column if not exists ldn_dba    real;
alter table public.noise_daily add column if not exists lc_day     real;
alter table public.noise_daily add column if not exists lc_night   real;
alter table public.noise_daily add column if not exists lcdn       real;
alter table public.noise_daily add column if not exists ld_minutes smallint;
alter table public.noise_daily add column if not exists ln_minutes smallint;
alter table public.noise_daily add column if not exists daily_traffic integer;

comment on table  public.noise_daily is 'One row per monitor per Denver local day, written by refresh_noise_daily() from noise_hourly and noise_minute. Kept forever; powers long-term views on the meter panels.';
comment on column public.noise_daily.day_minutes is 'Minutes in the local day (1380/1440/1500 on DST days); for today, minutes elapsed so far.';
comment on column public.noise_daily.minutes_online is 'Minutes with a noise_minute summary. Null for days before minute summaries started (Oct 26 2026).';
comment on column public.noise_daily.hours_with_data is 'Hours with any readings in noise_hourly (fallback uptime for older days).';
comment on column public.noise_daily.uptime is 'Share of the day the monitor was reporting, 0 to 1: minutes_online / day_minutes, or hours with data for days before (and the first day of) minute summaries.';
comment on column public.noise_daily.events is 'Flagged events (sirens excluded) outside hours set aside for wind or rain (weather_flags), matching the 14-day bars and Key Findings.';
comment on column public.noise_daily.la50 is 'Typical level: median of the minute L50 values, dBA.';
comment on column public.noise_daily.la90 is 'Background level: median of the minute L90 values, dBA.';
comment on column public.noise_daily.events_by_hour is 'Counted flagged events (same rule as events) per local clock hour, index 0 = midnight to 1 a.m.';
comment on column public.noise_daily.hours_set_aside is 'Hours set aside for wind or rain (any 15-minute slot in weather_aside).';
comment on column public.noise_daily.events_set_aside is 'Flagged events in hours set aside for wind or rain, left out of events.';
comment on column public.noise_daily.events_a is 'Counted events (rule as events) of class A: intense roar (85+ dBA) without the rumble.';
comment on column public.noise_daily.events_a_lf is 'Counted events (rule as events) of class A_LF: intense roar and intense rumble.';
comment on column public.noise_daily.events_lf is 'Counted events (rule as events) of class LF: intense rumble only.';
comment on column public.noise_daily.rumbles_by_hour is 'Counted events with a rumble (A_LF or LF) per local clock hour, index 0 = midnight to 1 a.m.';
comment on column public.noise_daily.ld_dba is 'Daytime (7 a.m. to 10 p.m.) energy average, dBA, wind/rain slots left out.';
comment on column public.noise_daily.ln_dba is 'Night (midnight to 7 a.m. and 10 p.m. to midnight) energy average, dBA, wind/rain slots left out.';
comment on column public.noise_daily.ldn_dba is 'Day-night average (DNL): 15 daytime hours and 9 night hours with 10 dB added at night. Null unless both parts have minutes.';
comment on column public.noise_daily.lc_day is 'As ld_dba, in dBC.';
comment on column public.noise_daily.lc_night is 'As ln_dba, in dBC.';
comment on column public.noise_daily.lcdn is 'As ldn_dba, in dBC (not an agency measure).';
comment on column public.noise_daily.ld_minutes is 'Minutes behind ld_dba (full day 900; DST days differ).';
comment on column public.noise_daily.ln_minutes is 'Minutes behind ln_dba (full night 540; DST days differ).';
comment on column public.noise_daily.daily_traffic is 'stations.daily_traffic at the last refresh of this day: the vehicles a day behind 1 in N.';

alter table public.noise_daily enable row level security;
select public.grant_api_access('public.noise_daily', '{select}');   -- the site reads it
-- grant_api_access only adds rights. This table was made (Nov 26) before the new-table rule, so it
-- started with the default full rights for anon and authenticated; take back everything but reading.
revoke insert, update, delete, truncate, references, trigger on public.noise_daily from anon, authenticated;
drop policy if exists "public can read daily summaries" on public.noise_daily;
create policy "public can read daily summaries" on public.noise_daily for select to anon, authenticated using (true);

create or replace function public.refresh_noise_daily(p_days_back integer default 2)
returns bigint
language plpgsql
set search_path to 'public'
as $function$
declare
  v_rows bigint;
  d1 date := (now() at time zone 'America/Denver')::date;
  d0 date := d1 - greatest(p_days_back, 0);
  t0 timestamptz := d0::timestamp at time zone 'America/Denver';
  t1 timestamptz := (d1 + 1)::timestamp at time zone 'America/Denver';
begin
  with h as (
    select nh.station_id,
           (nh.hour_start at time zone 'America/Denver')::date as day,
           extract(hour from nh.hour_start at time zone 'America/Denver')::int as hr,
           nh.readings, nh.events, nh.sirens, nh.leq_dba, nh.leq_dbc, nh.max_dba, nh.max_dbc,
           exists (select 1 from weather_aside a
                   where a.station_id = nh.station_id
                     and a.slot_start >= nh.hour_start and a.slot_start < nh.hour_start + interval '1 hour') as wet
    from noise_hourly nh
    where nh.hour_start >= t0 and nh.hour_start < t1
  ),
  hd as (
    select station_id, day,
           (count(*) filter (where readings > 0))::smallint as hours_with_data,
           (count(*) filter (where wet))::smallint as hours_set_aside,
           coalesce(sum(events) filter (where not wet), 0)::int as events,
           coalesce(sum(events) filter (where wet), 0)::int as events_set_aside,
           coalesce(sum(sirens), 0)::int as sirens,
           (10 * log(sum(readings * power(10::float8, leq_dba / 10.0)) filter (where leq_dba is not null)
                     / nullif(sum(readings) filter (where leq_dba is not null), 0)))::real as leq_dba,
           (10 * log(sum(readings * power(10::float8, leq_dbc / 10.0)) filter (where leq_dbc is not null)
                     / nullif(sum(readings) filter (where leq_dbc is not null), 0)))::real as leq_dbc,
           max(max_dba) as max_dba,
           max(max_dbc) as max_dbc
    from h group by 1, 2
  ),
  hb as (
    select k.station_id, k.day,
           array_agg(coalesce(x.e, 0)::smallint order by g) as events_by_hour
    from (select distinct station_id, day from h) k
    cross join generate_series(0, 23) g
    left join lateral (
      select sum(h.events) filter (where not h.wet) as e from h
      where h.station_id = k.station_id and h.day = k.day and h.hr = g
    ) x on true
    group by 1, 2
  ),
  cls as (   -- counted vehicles by kind and hour, same rule as noise_hourly.events (sirens out) and the same wet hours
    select l.station_id,
           (l."timestamp" at time zone 'America/Denver')::date as day,
           extract(hour from l."timestamp" at time zone 'America/Denver')::int as hr,
           l.event_class
    from noise_logs l
    where l."timestamp" >= t0 and l."timestamp" < t1
      and l.event_class is not null and l.is_siren is not true
      and not exists (select 1 from weather_aside a
                      where a.station_id = l.station_id
                        and a.slot_start >= date_trunc('hour', l."timestamp")
                        and a.slot_start <  date_trunc('hour', l."timestamp") + interval '1 hour')
  ),
  cd as (
    select k.station_id, k.day,
           coalesce(t.events_a, 0) as events_a, coalesce(t.events_a_lf, 0) as events_a_lf, coalesce(t.events_lf, 0) as events_lf,
           array_agg(coalesce(r.n, 0)::smallint order by g) as rumbles_by_hour
    from (select distinct station_id, day from h) k
    cross join generate_series(0, 23) g
    left join (select station_id, day,
                      (count(*) filter (where event_class = 'A'))::int    as events_a,
                      (count(*) filter (where event_class = 'A_LF'))::int as events_a_lf,
                      (count(*) filter (where event_class = 'LF'))::int   as events_lf
               from cls group by 1, 2) t on t.station_id = k.station_id and t.day = k.day
    left join (select station_id, day, hr, count(*) as n
               from cls where event_class in ('A_LF', 'LF') group by 1, 2, 3) r
           on r.station_id = k.station_id and r.day = k.day and r.hr = g
    group by k.station_id, k.day, t.events_a, t.events_a_lf, t.events_lf
  ),
  dn as (     -- day-night average parts from the minute summaries, wind/rain slots left out
    select nm.station_id,
           (nm.minute_start at time zone 'America/Denver')::date as day,
           (extract(hour from nm.minute_start at time zone 'America/Denver')::int between 7 and 21) as daytime,
           nm.n, nm.laeq, nm.lceq
    from noise_minute nm
    where nm.minute_start >= t0 and nm.minute_start < t1
      and not exists (select 1 from weather_aside a
                      where a.station_id = nm.station_id
                        and nm.minute_start >= a.slot_start and nm.minute_start < a.slot_start + interval '15 minutes')
  ),
  dnd as (
    select station_id, day,
           (10 * log(sum(n * power(10::float8, laeq / 10.0)) filter (where daytime and laeq is not null)
                     / nullif(sum(n) filter (where daytime and laeq is not null), 0))) as ld,
           (10 * log(sum(n * power(10::float8, laeq / 10.0)) filter (where not daytime and laeq is not null)
                     / nullif(sum(n) filter (where not daytime and laeq is not null), 0))) as ln,
           (10 * log(sum(n * power(10::float8, lceq / 10.0)) filter (where daytime and lceq is not null)
                     / nullif(sum(n) filter (where daytime and lceq is not null), 0))) as lcd,
           (10 * log(sum(n * power(10::float8, lceq / 10.0)) filter (where not daytime and lceq is not null)
                     / nullif(sum(n) filter (where not daytime and lceq is not null), 0))) as lcn,
           (count(*) filter (where daytime and laeq is not null))::smallint as ld_minutes,
           (count(*) filter (where not daytime and laeq is not null))::smallint as ln_minutes
    from dn group by 1, 2
  ),
  m as (
    select nm.station_id,
           (nm.minute_start at time zone 'America/Denver')::date as day,
           count(*)::smallint as minutes_online,
           (10 * log(sum(nm.n * power(10::float8, nm.laeq / 10.0)) filter (where nm.laeq is not null)
                     / nullif(sum(nm.n) filter (where nm.laeq is not null), 0)))::real as leq_dba,
           (10 * log(sum(nm.n * power(10::float8, nm.lceq / 10.0)) filter (where nm.lceq is not null)
                     / nullif(sum(nm.n) filter (where nm.lceq is not null), 0)))::real as leq_dbc,
           (percentile_cont(0.5) within group (order by nm.la50))::real as la50,
           (percentile_cont(0.5) within group (order by nm.la90))::real as la90
    from noise_minute nm
    where nm.minute_start >= t0 and nm.minute_start < t1
    group by 1, 2
  ),
  k as (
    select station_id, day from hd union select station_id, day from m
  ),
  j as (
    select k.station_id, k.day,
           least(
             extract(epoch from ((k.day + 1)::timestamp at time zone 'America/Denver')
                              - (k.day::timestamp at time zone 'America/Denver')) / 60,
             case when k.day = d1 then extract(epoch from now() - (d1::timestamp at time zone 'America/Denver')) / 60 end
           )::int as day_minutes,
           m.minutes_online,
           coalesce(hd.hours_with_data, 0::smallint) as hours_with_data,
           coalesce(hd.hours_set_aside, 0::smallint) as hours_set_aside,
           coalesce(hd.events, 0) as events,
           coalesce(hd.events_set_aside, 0) as events_set_aside,
           coalesce(hd.sirens, 0) as sirens,
           coalesce(m.leq_dba, hd.leq_dba) as leq_dba,
           coalesce(m.leq_dbc, hd.leq_dbc) as leq_dbc,
           hd.max_dba, hd.max_dbc, m.la50, m.la90,
           coalesce(hb.events_by_hour, array_fill(0::smallint, array[24])) as events_by_hour,
           coalesce(cd.events_a, 0) as events_a, coalesce(cd.events_a_lf, 0) as events_a_lf, coalesce(cd.events_lf, 0) as events_lf,
           coalesce(cd.rumbles_by_hour, array_fill(0::smallint, array[24])) as rumbles_by_hour,
           dnd.ld::real as ld_dba, dnd.ln::real as ln_dba,
           (10 * log((15 * power(10::float8, dnd.ld / 10.0) + 9 * power(10::float8, (dnd.ln + 10) / 10.0)) / 24))::real as ldn_dba,
           dnd.lcd::real as lc_day, dnd.lcn::real as lc_night,
           (10 * log((15 * power(10::float8, dnd.lcd / 10.0) + 9 * power(10::float8, (dnd.lcn + 10) / 10.0)) / 24))::real as lcdn,
           dnd.ld_minutes, dnd.ln_minutes,
           (select s.daily_traffic from stations s where s.id = k.station_id) as daily_traffic
    from k
    left join hd on hd.station_id = k.station_id and hd.day = k.day
    left join m  on m.station_id  = k.station_id and m.day  = k.day
    left join hb on hb.station_id = k.station_id and hb.day = k.day
    left join cd on cd.station_id = k.station_id and cd.day = k.day
    left join dnd on dnd.station_id = k.station_id and dnd.day = k.day
  )
  insert into noise_daily (station_id, day, day_minutes, minutes_online, hours_with_data, uptime,
                           events, sirens, leq_dba, leq_dbc, max_dba, max_dbc, la50, la90,
                           events_by_hour, hours_set_aside, events_set_aside,
                           events_a, events_a_lf, events_lf, rumbles_by_hour,
                           ld_dba, ln_dba, ldn_dba, lc_day, lc_night, lcdn, ld_minutes, ln_minutes, daily_traffic, updated_at)
  select station_id, day, greatest(day_minutes, 1)::smallint, minutes_online, hours_with_data,
         round(least(1.0, case when minutes_online is not null
                                    and day > (select (min(nm.minute_start) at time zone 'America/Denver')::date
                                               from noise_minute nm where nm.station_id = j.station_id)
                               then minutes_online::numeric / greatest(day_minutes, 1)
                               else hours_with_data * 60.0 / greatest(day_minutes, 1) end), 3)::real,
         events, sirens, leq_dba, leq_dbc, max_dba, max_dbc, la50, la90,
         events_by_hour, hours_set_aside, events_set_aside,
         events_a, events_a_lf, events_lf, rumbles_by_hour,
         ld_dba, ln_dba, ldn_dba, lc_day, lc_night, lcdn, ld_minutes, ln_minutes, daily_traffic, now()
  from j
  on conflict (station_id, day) do update set
    day_minutes = excluded.day_minutes, minutes_online = excluded.minutes_online,
    hours_with_data = excluded.hours_with_data, uptime = excluded.uptime,
    events = excluded.events, sirens = excluded.sirens,
    leq_dba = excluded.leq_dba, leq_dbc = excluded.leq_dbc,
    max_dba = excluded.max_dba, max_dbc = excluded.max_dbc,
    la50 = excluded.la50, la90 = excluded.la90,
    events_by_hour = excluded.events_by_hour,
    hours_set_aside = excluded.hours_set_aside, events_set_aside = excluded.events_set_aside,
    events_a = excluded.events_a, events_a_lf = excluded.events_a_lf, events_lf = excluded.events_lf,
    rumbles_by_hour = excluded.rumbles_by_hour,
    ld_dba = excluded.ld_dba, ln_dba = excluded.ln_dba, ldn_dba = excluded.ldn_dba,
    lc_day = excluded.lc_day, lc_night = excluded.lc_night, lcdn = excluded.lcdn,
    ld_minutes = excluded.ld_minutes, ln_minutes = excluded.ln_minutes,
    daily_traffic = excluded.daily_traffic,
    updated_at = now();
  get diagnostics v_rows = row_count;
  return v_rows;
end
$function$;

revoke execute on function public.refresh_noise_daily(integer) from public, anon, authenticated;

-- the hourly job (replaced if it exists, so re-running this file keeps one)
select cron.unschedule(jobid) from cron.job where jobname = 'noise-daily';
-- 5 days, not 2 (Dec 22 2026): the weather service can revise wind and rain a few days later, and a day that is no longer rebuilt kept
-- counting windy hours (Dec 18: 0 events set aside, 54 once rebuilt)
select cron.schedule('noise-daily', '27 * * * *', 'select public.refresh_noise_daily(5)');

-- Dec 6 2026: after adding the new columns, fill them in for every day since the start (about a second or two):
select public.refresh_noise_daily(400);

-- Quick look (run any time): meter-01's last two weeks
-- select day, round(uptime * 100) as pct_running, events, events_set_aside, round(la50::numeric, 1) as typical_dba
-- from public.noise_daily where station_id = 'meter-01' order by day desc limit 14;
-- and the day-night averages and kinds:
-- select day, round(ldn_dba::numeric, 1) as dnl, round(lcdn::numeric, 1) as dnl_dbc, ld_minutes, ln_minutes,
--        events, events_a, events_a_lf, events_lf, daily_traffic
-- from public.noise_daily where station_id = 'meter-01' order by day desc limit 14;
