-- BURST FACTS: the plain-language numbers behind "How much of the noise comes in bursts" on the Night Noise page.
--
-- For one monitor and period, night (midnight to 5 AM) and day (7 AM to 7 PM), station local time:
--   quiet_dba   how quiet it gets between vehicles: a typical hour's LA90 (the level beaten 90% of the time)
--   peak_dba    the loudest moment in a typical hour (median of each hour's LAmax)
--   burst_min   minutes per hour spent more than 3 dB above that hour's average: the "loud bursts"
--   burst_pct   the share of the hour's sound energy those minutes carry (the Intermittency Ratio, as on the chart)
--   hours       hours used
-- Same rules as the chart: hours with under 45 minutes of data, or set aside for wind or rain, are left out, and minutes
-- touched by an emergency siren are left out of every hour (research_set_aside_minutes, as research_hourly does since Nov 19 2026).
-- Each hour's minute histograms are merged first and counted exactly as research_hourly does (so burst_pct matches the
-- chart), which also keeps it well under a second.
-- Read-only; it uses only the public minute summaries. Safe to run again.
-- NEEDS: research_data.sql (noise_minute), weather_flags.sql (weather_flags) and research_set_asides.sql.

create or replace function public.burst_facts(p_station text, p_from timestamptz, p_to timestamptz,
                                               p_tz text default 'America/Denver')
returns table (period text, hours bigint, quiet_dba numeric, peak_dba numeric, burst_min numeric, burst_pct numeric)
language sql
stable
security invoker
set search_path = public
as $$
  with m as (
    select n.* from noise_minute n
    where n.station_id = p_station and n.minute_start >= p_from and n.minute_start < p_to
      and n.minute_start not in (select a.minute_start from public.research_set_aside_minutes(p_station, p_from, p_to) a
                                 where a.reason = 'siren')
  ),
  h as (     -- hours with at least 45 minutes of data, not set aside for wind or rain
    select date_trunc('hour', m.minute_start) as hr, max(m.lamax) as peak, sum(m.n) as n,
           10 * log(sum(m.n * power(10::float8, m.laeq / 10.0)) / sum(m.n)) as leq
    from m group by 1
    having count(*) >= 45
       and not exists (select 1 from weather_flags f
                       where f.station_id = p_station and f.hour_start = date_trunc('hour', min(m.minute_start)) and f.set_aside)
  ),
  bins as (  -- each hour's readings merged into 1 dB bins
    select date_trunc('hour', m.minute_start) as hr, e.key::int as lvl, sum(e.value::int) as cnt
    from m, jsonb_each_text(m.hist_a) e group by 1, 2
  ),
  per as (
    select h.hr, extract(hour from h.hr at time zone p_tz)::int as lh, h.peak,
           max(b.lvl) filter (where b.from_top >= 0.90 * b.total) as l90,
           sum(b.cnt) filter (where b.lvl > h.leq + 3)::numeric / sum(b.cnt) as burst_time,
           sum(b.cnt * power(10::float8, b.lvl / 10.0)) filter (where b.lvl > h.leq + 3) / sum(b.cnt * power(10::float8, b.lvl / 10.0)) as ir
    from h join (select bins.*, sum(cnt) over (partition by hr order by lvl desc) as from_top,
                        sum(cnt) over (partition by hr) as total from bins) b on b.hr = h.hr
    group by h.hr, h.peak
  ),
  t as (
    select case when lh between 0 and 4 then 'night' when lh between 7 and 18 then 'day' end as period, * from per
  )
  select period, count(*),
         round(percentile_cont(0.5) within group (order by l90)::numeric, 0),
         round(percentile_cont(0.5) within group (order by peak)::numeric, 0),
         round((avg(burst_time) * 60)::numeric, 1),
         round((percentile_cont(0.5) within group (order by ir) * 100)::numeric, 0)
  from t where period is not null group by period order by period desc;
$$;
grant execute on function public.burst_facts(text, timestamptz, timestamptz, text) to anon, authenticated;
notify pgrst, 'reload schema';

-- CHECK (run on its own): the last 14 days at meter-01
--   select * from public.burst_facts('meter-01', now() - interval '14 days', now());
