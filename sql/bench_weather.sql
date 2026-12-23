-- BENCH STATION WEATHER (Dec 20 2026): give bench-zero real weather, and stop the audio "rain heard" rule from judging it.
--
-- WHY: bench-zero was inactive, so the weather job (which skips inactive stations) never fetched wind or rain for it. Its only weather
-- check was "rain heard" (weather_15min.sql), which compares each 15-minute slot with the same hour over the previous 14 days. Bench-zero's
-- previous days were indoors (background about 30 dB LA90); outdoors since Dec 15 it reads 45-54 dB, so about 95% of its slots were
-- flagged as rain (Dec 18: 96 of 96) and nearly every pass was set aside. The bass-gap half of the rule barely fired: it was the
-- "8 dB above usual" half. It clears itself once the indoor days leave the 14-day window (about Dec 29), but until then:
--   1. bench-zero is ACTIVE (it uses the placeholder pin at the Federal Blvd map position, no report_location, so no 311 report is
--      possible). It shows on the map and station list while the site is private: set is_active back to false before the site goes public.
--   2. weather_slot_reason() skips the "rain heard" step for bench-zero. Wind and rain from the weather data still apply.
--      To end this exception (after about Dec 29): rerun weather_15min.sql, which restores the function.
--   3. The last days of weather are fetched and the set-aside slots are rebuilt.
--
-- WHAT TO RUN: meter_test_times.sql first, then paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again. Then, a minute later, run
--   select public.weather_collect(false);   and   select public.weather_aside_refresh(now() - interval '8 days', now());
-- (the weather answers arrive a little after they are asked for).

update public.stations set is_active = true where id = 'bench-zero';

create or replace function public.weather_slot_reason(p_station text, p_slot timestamptz)
returns text
language sql
stable
security invoker
set search_path = public
as $$
  select case
    when public.meter_test_slot(p_station, p_slot) then 'meter test'   -- our own tests at the monitor (meter_test_times.sql)
    when exists (select 1 from public.weather_hourly h
                 where h.station_id = p_station and h.hour_start = date_trunc('hour', p_slot)
                   and (coalesce(h.wind_mph, 0) >= 11 or coalesce(h.gust_mph, 0) >= 30))
      then 'wind'
    when exists (select 1 from public.weather_15min q
                 where q.station_id = p_station
                   and q.slot_start between p_slot - interval '15 minutes' and p_slot + interval '15 minutes'
                   and q.precip_mm >= 0.1)
      then 'rain'
    -- no 15-minute data for this hour (older history): fall back to the hourly total
    when not exists (select 1 from public.weather_15min q
                     where q.station_id = p_station and q.slot_start >= date_trunc('hour', p_slot)
                       and q.slot_start < date_trunc('hour', p_slot) + interval '1 hour')
         and exists (select 1 from public.weather_hourly h
                     where h.station_id = p_station and h.hour_start = date_trunc('hour', p_slot)
                       and coalesce(h.precip_mm, 0) >= 0.2)
      then 'rain'
    -- bench-zero is left out of "rain heard" until its indoor days age out of the 14-day baseline (see the top of this file)
    when p_station <> 'bench-zero'
         and public.weather_acoustic_on()
         and exists (select 1 from public.weather_acoustic a
                     where a.station_id = p_station and a.slot_start = p_slot and a.wet)
      then 'rain (heard)'
  end
$$;
grant execute on function public.weather_slot_reason(text, timestamptz) to anon, authenticated;

select public.weather_backfill(8);
select public.weather_backfill_15min(8);
