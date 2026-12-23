-- METER TEST TIMES (Dec 21 2026): times when sound at a monitor came from our own testing, not from the street.
--
-- WHY: speaker tests beside a monitor (calibration tones, pink noise) are logged like any other sound, so they were counted as
-- extremely loud vehicles and raised the day-night average (Dec 17 at meter-01: 79.1 dB with the tests, 70.7 without). These times
-- are now set aside exactly like wind and rain, so every count and average that skips bad weather skips them too. Nothing is
-- deleted: the readings, passes and events stay in their tables.
--
-- HOW IT WORKS: meter_test_slot() lists the times. weather_slot_reason() (weather_15min.sql and bench_weather.sql) asks it first and
-- answers 'meter test'. The finest step is 15 minutes, and counts of vehicles leave out the whole hour, as they do for weather.
--
-- WHAT TO RUN, AND IN WHAT ORDER: this file BEFORE weather_15min.sql or bench_weather.sql. Paste the whole file and press Run. Safe to
-- run again. TO ADD A TEST: add a line below (Denver time), run this file, then rebuild the days it touches:
--   select public.weather_aside_refresh('2026-12-17 00:00 America/Denver', now());   select public.refresh_noise_daily(10);
-- A finished month's figures (monthly_stats) also need  select public.refresh_monthly_stats('2026-12-01');  once the month is over.

create or replace function public.meter_test_slot(p_station text, p_slot timestamptz)
returns boolean
language sql
immutable
security invoker
set search_path = public
as $$
  select exists (
    select 1 from (values
      -- station,     from,                                             to (not included)
      ('meter-01',   timestamptz '2026-12-17 19:45:00-07', timestamptz '2026-12-17 20:00:00-07'),   -- speaker tones, 63 to 100 Hz
      ('bench-zero', timestamptz '2026-12-17 19:45:00-07', timestamptz '2026-12-17 20:00:00-07'),
      ('meter-01',   timestamptz '2026-12-17 22:30:00-07', timestamptz '2026-12-17 23:00:00-07'),   -- 80 Hz tone, then level steps with pink noise
      ('bench-zero', timestamptz '2026-12-17 22:30:00-07', timestamptz '2026-12-17 23:00:00-07'),
      ('meter-01',   timestamptz '2026-12-19 20:15:00-07', timestamptz '2026-12-19 20:30:00-07')    -- 116 to 120 dBA three times in 11 s at 8:24 PM; source not confirmed, set aside by the owner Dec 21
    ) as t(station_id, t_from, t_to)
    where t.station_id = p_station and p_slot < t.t_to and p_slot + interval '15 minutes' > t.t_from
  )
$$;
grant execute on function public.meter_test_slot(text, timestamptz) to anon, authenticated;
