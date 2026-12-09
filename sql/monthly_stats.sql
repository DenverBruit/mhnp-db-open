-- One row per monitor per finished Denver month: the numbers behind Key Findings, the welcome card, the council email and
-- the one-page PDF brief, so they hold still for a month instead of changing every day (Dec 3 2026).
--
-- WHAT TO RUN, AND IN WHAT ORDER: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again.
-- Run it AFTER noise_daily.sql, speedup.sql (weather_aside) and loud_level_50ft.sql (distance_adjust_db). The last line
-- fills in last month at once. When several parts change: database (this file), then meters (nothing changes there),
-- then the website. Until this has run, the site keeps showing the last 14 days.
--
-- Rules, the same as the 14-day charts: sirens left out; a whole hour is left out if any 15-minute slot in it was set aside
-- for wind or rain; only days the monitor was reporting at least half the time count. A night starts at 10 PM on its date
-- and ends at 7 AM the next morning. The day-night average (Ldn) adds 10 dB to 10 PM to 7 AM and needs half a day of minutes.

create table if not exists public.monthly_stats (
  station_id  text    not null,
  month       date    not null,              -- first day of the month
  days        integer not null,              -- days the monitor was reporting at least half the time
  days_with   integer not null,              -- of those, days with an extremely loud vehicle
  events      integer not null,
  lf          integer not null,              -- intense rumbles
  night       integer not null,              -- events from 10 PM to 7 AM
  nights_loud integer not null,              -- nights with at least one intense roar
  night_ge70  integer not null default 0,    -- night events (10 PM to 7 AM) of at least 70 dBA: enough to top 45 dB inside with windows closed (Dec 8 2026)
  peak_dba    real,                          -- loudest intense roar
  level99_50ft real,                         -- loudest 1% of intense roars, at 50 ft (null under 100 roars)
  ldn_days    integer not null default 0,
  ldn_over65  integer not null default 0,
  ldn_low     real,                          -- 10th and 90th percentile of the daily Ldn
  ldn_high    real,
  daily       jsonb   not null default '[]', -- [[day of month, roars, rumbles, reporting 0/1], ...]
  updated_at  timestamptz not null default now(),
  primary key (station_id, month)
);
alter table public.monthly_stats add column if not exists night_ge70 integer not null default 0;  -- for a table made before Dec 8 2026
comment on table public.monthly_stats is 'One row per monitor per finished Denver month, written by refresh_monthly_stats(). Powers Key Findings, the council email and the PDF brief.';

alter table public.monthly_stats enable row level security;
select public.grant_api_access('public.monthly_stats', '{select}');
revoke insert, update, delete, truncate, references, trigger on public.monthly_stats from anon, authenticated;
drop policy if exists "public can read monthly figures" on public.monthly_stats;
create policy "public can read monthly figures" on public.monthly_stats for select to anon, authenticated using (true);

-- p_month: any date in the month wanted; left out, last month.
create or replace function public.refresh_monthly_stats(p_month date default null)
returns bigint
language plpgsql
set search_path to 'public'
as $function$
declare
  m0 date := date_trunc('month', coalesce(p_month, ((now() at time zone 'America/Denver')::date - interval '1 month')::date))::date;
  m1 date := (m0 + interval '1 month')::date;
  t0 timestamptz := m0::timestamp at time zone 'America/Denver';
  t1 timestamptz := m1::timestamp at time zone 'America/Denver';
  v_rows bigint;
begin
  if t1 > now() then
    raise exception 'The month starting % is not over yet', m0;
  end if;

  with d as (                                             -- the days that count
    select nd.station_id, nd.day from noise_daily nd
    where nd.day >= m0 and nd.day < m1 and nd.uptime >= 0.5
  ),
  ev as (                                                 -- events, with the morning after the last night
    select l.station_id, l.event_class, l.dba, l."timestamp" at time zone 'America/Denver' as t
    from noise_logs l
    where l.is_siren is not true and l.event_class is not null
      and l."timestamp" >= t0 and l."timestamp" < t1 + interval '7 hours'
      and not exists (select 1 from weather_aside a
                      where a.station_id = l.station_id
                        and a.slot_start >= date_trunc('hour', l."timestamp")
                        and a.slot_start <  date_trunc('hour', l."timestamp") + interval '1 hour')
  ),
  kept as (                                               -- events on a counted day
    select ev.* from ev join d on d.station_id = ev.station_id and d.day = ev.t::date
  ),
  tot as (
    select station_id,
           count(distinct t::date)::int as days_with,
           count(*)::int as events,
           (count(*) filter (where event_class = 'LF'))::int as lf,
           (count(*) filter (where extract(hour from t) >= 22 or extract(hour from t) < 7))::int as night,
           (count(*) filter (where (extract(hour from t) >= 22 or extract(hour from t) < 7) and dba >= 70))::int as night_ge70,
           max(dba) filter (where event_class in ('A', 'A_LF')) as peak_dba,
           case when count(*) filter (where event_class in ('A', 'A_LF')) >= 100 then
             percentile_cont(0.99) within group (order by dba) filter (where event_class in ('A', 'A_LF'))
           end as p99
    from kept group by 1
  ),
  nl as (
    select d.station_id, count(*)::int as nights_loud
    from d
    where exists (select 1 from ev
                  where ev.station_id = d.station_id and ev.event_class in ('A', 'A_LF')
                    and ev.t >= d.day + time '22:00' and ev.t < d.day + 1 + time '07:00')
    group by 1
  ),
  per_day as (
    select d.station_id, d.day,
           (count(k.t) filter (where k.event_class in ('A', 'A_LF')))::int as roars,
           (count(k.t) filter (where k.event_class = 'LF'))::int as rumbles
    from d left join kept k on k.station_id = d.station_id and k.t::date = d.day
    group by 1, 2
  ),
  daily as (
    select s.station_id,
           jsonb_agg(jsonb_build_array(extract(day from g.day)::int, coalesce(p.roars, 0), coalesce(p.rumbles, 0),
                                       case when p.day is null then 0 else 1 end) order by g.day) as daily,
           (count(p.day))::int as days
    from (select distinct station_id from d) s
    cross join (select generate_series(m0, m1 - 1, interval '1 day')::date as day) g
    left join per_day p on p.station_id = s.station_id and p.day = g.day
    group by 1
  ),
  mins as (
    select n.station_id, n.minute_start at time zone 'America/Denver' as t, n.laeq
    from noise_minute n
    where n.laeq is not null and n.minute_start >= t0 and n.minute_start < t1
      and not exists (select 1 from weather_aside a
                      where a.station_id = n.station_id
                        and a.slot_start >= date_trunc('hour', n.minute_start)
                        and a.slot_start <  date_trunc('hour', n.minute_start) + interval '1 hour')
  ),
  ldn_day as (
    select station_id, t::date as day,
           10 * log(avg(power(10::float8, (laeq + case when extract(hour from t) >= 22 or extract(hour from t) < 7
                                                        then 10 else 0 end) / 10.0))) as ldn
    from mins group by 1, 2
    having count(*) >= 720
  ),
  ldn as (
    select station_id, count(*)::int as ldn_days, (count(*) filter (where ldn > 65))::int as ldn_over65,
           percentile_cont(0.1) within group (order by ldn) as ldn_low,
           percentile_cont(0.9) within group (order by ldn) as ldn_high
    from ldn_day group by 1
  )
  insert into monthly_stats as ms (station_id, month, days, days_with, events, lf, night, night_ge70, nights_loud, peak_dba,
                                   level99_50ft, ldn_days, ldn_over65, ldn_low, ldn_high, daily, updated_at)
  select daily.station_id, m0, daily.days,
         coalesce(tot.days_with, 0), coalesce(tot.events, 0), coalesce(tot.lf, 0), coalesce(tot.night, 0), coalesce(tot.night_ge70, 0),
         coalesce(nl.nights_loud, 0), tot.peak_dba,
         round((tot.p99 + coalesce(distance_adjust_db(daily.station_id, 50), 0))::numeric, 1)::real,
         coalesce(ldn.ldn_days, 0), coalesce(ldn.ldn_over65, 0),
         round(ldn.ldn_low::numeric, 1)::real, round(ldn.ldn_high::numeric, 1)::real,
         daily.daily, now()
  from daily
  left join tot using (station_id)
  left join nl  using (station_id)
  left join ldn using (station_id)
  on conflict (station_id, month) do update set
    days = excluded.days, days_with = excluded.days_with, events = excluded.events, lf = excluded.lf,
    night = excluded.night, night_ge70 = excluded.night_ge70, nights_loud = excluded.nights_loud, peak_dba = excluded.peak_dba,
    level99_50ft = excluded.level99_50ft, ldn_days = excluded.ldn_days, ldn_over65 = excluded.ldn_over65,
    ldn_low = excluded.ldn_low, ldn_high = excluded.ldn_high, daily = excluded.daily, updated_at = excluded.updated_at;
  get diagnostics v_rows = row_count;
  return v_rows;
end
$function$;
revoke all on function public.refresh_monthly_stats(date) from public, anon, authenticated;

-- Last month, again each day for the first week of a month (10:41 UTC), so late wind and rain flags are in.
select cron.schedule('monthly-stats', '41 10 1-7 * *', 'select public.refresh_monthly_stats()');

notify pgrst, 'reload schema';

-- Fill in last month now.
select public.refresh_monthly_stats();
