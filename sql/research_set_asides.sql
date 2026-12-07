-- RESEARCH SET-ASIDES: leave sirens and wind/rain out of the research averages (hourly Leq, Lday/Levening/Lnight, Lden).
--
-- WHY: research_hourly() and research_daily() (research_data.sql) averaged every minute the monitor sent. The event counts
-- already leave out sirens and wind/rain, and the methods page says the averages do too, but they didn't. On meter-01's
-- 30 days to Nov 19 2026, 194 sirens touched 225 of 34,815 minutes (0.6% of the time) and raised the overall LAeq from
-- 66.6 to 67.1 dBA: enough to matter next to CDOT's 66 dBA and the 65 dB lines.
--
-- WHAT IT DOES:
--   research_set_aside_minutes(station, from, to)   every minute left out, and why: 'siren', or 'weather: wind' /
--                                                     'weather: rain' / 'weather: rain (heard)'.
--     Siren: the minute overlaps a siren event's loud pass (from noise_passes) with 10 s either side. An event with no
--            matching pass gets 15 s either side of its time (then the same 10 s margin).
--     Weather: the minute is in a 15-minute slot set aside in weather_aside (the same rule as every count on the site).
--   research_hourly() / research_daily()   now average only the minutes that are kept. Percentiles, maxima and the
--     Intermittency Ratio use the kept minutes too. Coverage = kept readings / expected readings, so a set-aside stretch
--     lowers coverage (and a period that loses too much shows up as partial). Two columns are added at the end:
--     siren_minutes and weather_minutes (a minute that is both is counted as weather). An hour that was entirely set aside
--     still gets a row, with empty levels, so the gap is explained.
--
-- WHAT DOESN'T CHANGE: noise_minute itself (nothing is deleted), the Pi, the site, and every event count.
-- A siren quieter than the event threshold isn't detected at all, so it stays in the averages (its effect is small).
--
-- HOW TO RUN: after research_data.sql, weather_15min.sql and speedup.sql (weather_aside). Paste the whole file and press Run.
-- Safe to run more than once. If research_data.sql is ever re-run, run this file again afterwards.

-- ===== Which minutes are left out, and why ==================================================================================
create or replace function public.research_set_aside_minutes(p_station text, p_from timestamptz, p_to timestamptz)
returns table (minute_start timestamptz, reason text)
language sql stable security invoker
set search_path = public
as $$
  with sirens as (
    select coalesce(p.start_at, l."timestamp" - interval '15 seconds') - interval '10 seconds' as s_from,
           coalesce(p.start_at + make_interval(secs => p.duration_s::float8), l."timestamp" + interval '15 seconds')
             + interval '10 seconds' as s_to
    from public.noise_logs l
    left join lateral (
      select np.start_at, np.duration_s from public.noise_passes np
      where np.station_id = l.station_id
        and l."timestamp" between np.start_at - interval '2 seconds'
                              and np.start_at + make_interval(secs => np.duration_s::float8) + interval '2 seconds'
      order by np.start_at desc limit 1
    ) p on true
    where l.station_id = p_station and l.is_siren
      and l."timestamp" >= p_from - interval '2 minutes' and l."timestamp" < p_to + interval '2 minutes'
  ),
  siren_min as (   -- every minute a siren span touches (listing them is far faster than testing each minute)
    select distinct g as minute_start
    from sirens s, generate_series(date_trunc('minute', s.s_from), s.s_to, interval '1 minute') g
    where g < s.s_to
  )
  select nm.minute_start,
         case when a.reason is not null then 'weather: ' || a.reason else 'siren' end
  from public.noise_minute nm
  left join public.weather_aside a
    on a.station_id = nm.station_id and a.slot_start = public.weather_slot_of(nm.minute_start)
  left join siren_min sm on sm.minute_start = nm.minute_start
  where nm.station_id = p_station and nm.minute_start >= p_from and nm.minute_start < p_to
    and (a.reason is not null or sm.minute_start is not null)
  order by 1
$$;
grant execute on function public.research_set_aside_minutes(text, timestamptz, timestamptz) to anon, authenticated;

-- ===== Hourly research summary (replaces research_data.sql's version: two columns added, so it is dropped first) ==========
drop function if exists public.research_hourly(text, timestamptz, timestamptz);
create function public.research_hourly(p_station text, p_from timestamptz, p_to timestamptz)
returns table (
  hour_start timestamptz, minutes integer, coverage real,
  laeq real, lceq real, lamax real, lcmax real,
  la10 real, la50 real, la90 real, lc10 real, lc50 real, lc90 real,
  ir_a real, ir_c real, sec_a integer, sec_lf integer,
  siren_minutes integer, weather_minutes integer
)
language sql stable security invoker
set search_path = public
as $$
  with aside as (
    select * from public.research_set_aside_minutes(p_station, p_from, p_to)
  ),
  allm as (
    select nm.*, a.reason
    from public.noise_minute nm left join aside a on a.minute_start = nm.minute_start
    where nm.station_id = p_station and nm.minute_start >= p_from and nm.minute_start < p_to
  ),
  m as (select * from allm where reason is null),          -- the kept minutes
  hrs as (
    select date_trunc('hour', minute_start) as hr,
           count(*) filter (where reason = 'siren')::int as siren_minutes,
           count(*) filter (where reason like 'weather%')::int as weather_minutes
    from allm group by 1
  ),
  h as (
    select date_trunc('hour', minute_start) as hr, count(*)::int as minutes, sum(n)::real as n,
           10 * log(sum(n * power(10::float8, laeq / 10.0)) / sum(n)) as laeq,
           10 * log(sum(n * power(10::float8, lceq / 10.0)) / sum(n)) as lceq,
           max(lamax) as lamax, max(lcmax) as lcmax, sum(sec_a)::int as sec_a, sum(sec_lf)::int as sec_lf
    from m group by 1
  ),
  bins as (   -- merged histograms of the kept minutes: (hour, scale, level, readings)
    select date_trunc('hour', m.minute_start) as hr, 'a' as sc, e.key::int as lvl, sum(e.value::int) as cnt
    from m, jsonb_each_text(m.hist_a) e group by 1, 2, 3
    union all
    select date_trunc('hour', m.minute_start), 'c', e.key::int, sum(e.value::int)
    from m, jsonb_each_text(m.hist_c) e group by 1, 2, 3
  ),
  cum as (
    select b.*, sum(cnt) over (partition by hr, sc order by lvl desc) as from_top, sum(cnt) over (partition by hr, sc) as total,
           cnt * power(10::float8, lvl / 10.0) as energy
    from bins b
  ),
  pct as (
    select c.hr, c.sc,
           max(lvl) filter (where from_top >= 0.10 * total) as l10,
           max(lvl) filter (where from_top >= 0.50 * total) as l50,
           max(lvl) filter (where from_top >= 0.90 * total) as l90,
           100.0 * sum(energy) filter (where lvl > (case c.sc when 'a' then h.laeq else h.lceq end) + 3) / nullif(sum(energy), 0) as ir
    from cum c join h on h.hr = c.hr
    group by 1, 2
  )
  select x.hr, coalesce(h.minutes, 0), round((coalesce(h.n, 0) / (60 * 240.0))::numeric, 3)::real,
         round(h.laeq::numeric, 1)::real, round(h.lceq::numeric, 1)::real, h.lamax, h.lcmax,
         pa.l10::real, pa.l50::real, pa.l90::real, pc.l10::real, pc.l50::real, pc.l90::real,
         case when h.hr is not null then round(coalesce(pa.ir, 0)::numeric, 1)::real end,
         case when h.hr is not null then round(coalesce(pc.ir, 0)::numeric, 1)::real end,
         h.sec_a, h.sec_lf, x.siren_minutes, x.weather_minutes
  from hrs x
  left join h on h.hr = x.hr
  left join pct pa on pa.hr = x.hr and pa.sc = 'a'
  left join pct pc on pc.hr = x.hr and pc.sc = 'c'
  order by x.hr;
$$;
grant execute on function public.research_hourly(text, timestamptz, timestamptz) to anon, authenticated;

-- ===== Daily research summary, Denver time (replaces research_data.sql's version: two columns added) ======================
-- Same day and period rules as before: a "day" runs 7 am to 7 am; Lday 7 am-7 pm, Levening 7-10 pm, Lnight 10 pm-7 am.
drop function if exists public.research_daily(text, date, date);
create function public.research_daily(p_station text, p_from date, p_to date)
returns table (
  day date, lday real, levening real, lnight real, lden real,
  coverage_day real, coverage_evening real, coverage_night real,
  lnight_c real, sec_a integer, sec_lf integer,
  siren_minutes integer, weather_minutes integer
)
language sql stable security invoker
set search_path = public
as $$
  with bounds as (
    select (p_from::timestamp + interval '7 hours') at time zone 'America/Denver' as t0,
           ((p_to + 1)::timestamp + interval '7 hours') at time zone 'America/Denver' as t1
  ),
  aside as (
    select a.* from bounds b, public.research_set_aside_minutes(p_station, b.t0, b.t1) a
  ),
  t as (
    select ((nm.minute_start at time zone 'America/Denver') - interval '7 hours')::date as d,
           case when extract(hour from nm.minute_start at time zone 'America/Denver') >= 7
                 and extract(hour from nm.minute_start at time zone 'America/Denver') < 19 then 'day'
                when extract(hour from nm.minute_start at time zone 'America/Denver') >= 19
                 and extract(hour from nm.minute_start at time zone 'America/Denver') < 22 then 'evening'
                else 'night' end as period,
           nm.n, nm.laeq, nm.lceq, nm.sec_a, nm.sec_lf, a.reason
    from bounds b
    join public.noise_minute nm on nm.station_id = p_station and nm.minute_start >= b.t0 and nm.minute_start < b.t1
    left join aside a on a.minute_start = nm.minute_start
  ),
  p as (   -- levels from the kept minutes only
    select d, period, sum(n)::float8 as n,
           10 * log(sum(n * power(10::float8, laeq / 10.0)) / sum(n)) as la,
           10 * log(sum(n * power(10::float8, lceq / 10.0)) / sum(n)) as lc,
           sum(sec_a) as sec_a, sum(sec_lf) as sec_lf
    from t where reason is null group by 1, 2
  ),
  s as (
    select d, count(*) filter (where reason = 'siren')::int as siren_minutes,
              count(*) filter (where reason like 'weather%')::int as weather_minutes
    from t group by 1
  ),
  w as (
    select s.d,
           max(la) filter (where period = 'day') as ld, max(la) filter (where period = 'evening') as le,
           max(la) filter (where period = 'night') as ln, max(lc) filter (where period = 'night') as lnc,
           coalesce(max(p.n) filter (where period = 'day'), 0) / (12 * 3600 * 4.0) as cd,
           coalesce(max(p.n) filter (where period = 'evening'), 0) / (3 * 3600 * 4.0) as ce,
           coalesce(max(p.n) filter (where period = 'night'), 0) / (9 * 3600 * 4.0) as cn,
           sum(p.sec_a)::int as sec_a, sum(p.sec_lf)::int as sec_lf,
           s.siren_minutes, s.weather_minutes
    from s left join p on p.d = s.d
    group by s.d, s.siren_minutes, s.weather_minutes
  )
  select d, round(ld::numeric, 1)::real, round(le::numeric, 1)::real, round(ln::numeric, 1)::real,
         case when ld is not null and le is not null and ln is not null then
           round((10 * log((12 * power(10::float8, ld / 10) + 3 * power(10::float8, (le + 5) / 10) + 9 * power(10::float8, (ln + 10) / 10)) / 24))::numeric, 1)::real
         end,
         round(cd::numeric, 3)::real, round(ce::numeric, 3)::real, round(cn::numeric, 3)::real,
         round(lnc::numeric, 1)::real, sec_a, sec_lf, siren_minutes, weather_minutes
  from w
  where d >= p_from and d <= p_to
  order by d;
$$;
grant execute on function public.research_daily(text, date, date) to anon, authenticated;

notify pgrst, 'reload schema';

-- ===== CHECKS (run one at a time, without the leading "--") ==================================================================
-- What was left out over the last week, by reason:
--   select reason, count(*) from public.research_set_aside_minutes('meter-01', now() - interval '7 days', now()) group by 1;
-- Hourly and daily summaries now carry siren_minutes and weather_minutes at the end:
--   select * from public.research_hourly('meter-01', now() - interval '1 day', now());
--   select * from public.research_daily('meter-01', current_date - 7, current_date);
