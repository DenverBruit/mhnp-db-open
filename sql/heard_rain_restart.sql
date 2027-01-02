-- HEARD RAIN STARTS AGAIN AT METER-01 (Jan 1 2027). Run once in the Supabase SQL editor: paste the whole file and press Run.
-- Safe to run again. NEEDS: weather_15min.sql, speedup.sql (and bench_weather.sql, if used) already run.
--
-- WHY: "rain the monitor heard" compares each 15 minutes with the same station's previous 14 days. meter-01's hardware changed
-- at midnight on Jan 1 2027, and the new meter's background has a smaller bass gap than the old one's, which looks like rain.
-- On the dry night of Jan 1 it set aside about a dozen 15-minute slots.
--
-- WHAT CHANGES: from Jan 1, meter-01 compares only with readings from Jan 1 on. It needs 5 days at each hour, so the heard-rain
-- check pauses there until about Jan 6. Wind and forecast rain still apply. Nothing before Jan 1 is judged differently.
--
-- The function below is the same as in weather_15min.sql (a test checks that). This file exists so that weather_15min.sql
-- does not have to be run again, which would undo later changes made by bench_weather.sql and speedup.sql.

create or replace function public.weather_acoustic_fill(p_from timestamptz, p_to timestamptz, p_station text default null)
returns integer
language plpgsql
set search_path = public
as $fn$
declare
  n integer;
begin
  with mins as (
    select m.station_id, public.weather_slot_of(m.minute_start) as slot_start, m.la90, m.lc90 - m.la90 as gap
    from public.noise_minute m
    where (p_station is null or m.station_id = p_station)
      and m.minute_start >= public.weather_slot_of(p_from) - interval '14 days'
      and m.minute_start < least(p_to, now())
      and m.la90 is not null and m.lc90 is not null
  ),
  slots as (
    select station_id, slot_start, count(*)::int as minutes,
           percentile_cont(0.5) within group (order by la90) as la90,
           percentile_cont(0.5) within group (order by gap) as gap90,
           extract(hour from slot_start at time zone 'America/Denver')::int as local_hour,
           (slot_start at time zone 'America/Denver')::date as local_day
    from mins group by 1, 2
    having count(*) >= 10
  ),
  dry as (    -- slots not set aside for any reason: the "usual" comes only from these
    select s.* from slots s
    where public.weather_slot_reason(s.station_id, s.slot_start) is null
  ),
  target as (
    select s.* from slots s
    where s.slot_start >= public.weather_slot_of(p_from) and s.slot_start + interval '15 minutes' <= least(p_to, now())
  ),
  judged as (
    select t.station_id, t.slot_start, t.minutes, t.la90, t.gap90, b.base_la90, b.base_gap90, b.base_days
    from target t
    cross join lateral (
      select percentile_cont(0.5) within group (order by d.la90) as base_la90,
             percentile_cont(0.5) within group (order by d.gap90) as base_gap90,
             count(distinct d.local_day)::int as base_days
      from dry d
      where d.station_id = t.station_id and d.local_hour = t.local_hour
        and d.slot_start < t.slot_start and d.slot_start >= t.slot_start - interval '14 days'
        -- New hardware at meter-01 from Jan 1 2027 (midnight Denver): slots from then on compare only with its own readings.
        -- Earlier slots are judged as before. (heard_rain_restart.sql)
        and (t.station_id <> 'meter-01' or t.slot_start < '2027-01-01 07:00+00'::timestamptz
             or d.slot_start >= '2027-01-01 07:00+00'::timestamptz)
    ) b
  )
  insert into public.weather_acoustic as w (station_id, slot_start, minutes, la90, gap90, base_la90, base_gap90, base_days, wet, updated_at)
  select station_id, slot_start, minutes, la90, gap90, base_la90, base_gap90, base_days,
         coalesce(base_days >= 5 and (
           (gap90 <= base_gap90 - 4 and la90 >= base_la90 + 3) or la90 >= base_la90 + 8), false),
         now()
  from judged
  on conflict (station_id, slot_start) do update
    set minutes = excluded.minutes, la90 = excluded.la90, gap90 = excluded.gap90, base_la90 = excluded.base_la90,
        base_gap90 = excluded.base_gap90, base_days = excluded.base_days, wet = excluded.wet, updated_at = excluded.updated_at;
  get diagnostics n = row_count;
  return n;
end
$fn$;
revoke all on function public.weather_acoustic_fill(timestamptz, timestamptz, text) from public, anon, authenticated;

-- judge the slots since the change again, then rebuild the set-aside list from them
select public.weather_acoustic_fill('2027-01-01 07:00+00', now());
select public.weather_aside_refresh('2027-01-01 07:00+00', now());
