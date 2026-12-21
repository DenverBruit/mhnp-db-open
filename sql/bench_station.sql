-- BENCH STATION: a hidden station for testing a new or rebuilt meter before it goes to a real station (Nov 2026)
--
-- Any meter on the bench reports as station 'bench-zero'. The station is inactive (is_active = false), so:
--   * it is not on the map or in the site's station list, and the site can't queue 311 reports for it;
--   * it has no report_location, so no 311 report can ever be filed for it.
-- (Dec 20 2026: it is now active so it gets weather; see bench_weather.sql.) Its readings still land in noise_logs (a few site-wide totals count every station), so clear them out when testing is done (STEP 3).
-- Safe to run again: it never changes an existing bench-zero row.

insert into public.stations (id, name, address, latitude, longitude, is_active, status, corridor, sensor_distance_ft)
values ('bench-zero', 'Bench test (not public)', 'Bench (not deployed)', 39.7669, -105.0251, false, 'active', 'Bench test', 50)
on conflict (id) do nothing;

-- ===== STEPS: one at a time, copy each statement WITHOUT the leading "--" =========================================================
-- STEP 1, once the Pi is built (its serial: awk '/^Serial/ {print $3}' /proc/cpuinfo, or setup.sh prints it):
--   select public.issue_device_token('PASTE-THE-SERIAL', 'bench-zero');
--         Copy the mhnd_... value (shown only once) into the Pi with:  cd ~/Documents && ./setup.sh token
--
-- STEP 2, while testing: watch it in the spotter page by typing bench-zero as the sensor name, or:
--   select "timestamp", dba, dbc, event_class, audio_group from public.noise_logs where station_id = 'bench-zero'
--    order by "timestamp" desc limit 20;
--
-- STEP 3, when it passes and moves to its real station (e.g. meter-01):
--   a) stop the Pi it replaces, and cut that Pi off:   select public.revoke_device_token('OLD-PI-SERIAL');
--   b) move this Pi to the real station (same token keeps working; it notices within 10 minutes, or restart it):
--        update public.devices set station_id = 'meter-01' where hardware_serial = 'PASTE-THE-SERIAL';
--   c) clear the bench readings (every table that keeps per-station data; the bench station itself stays for the next build):
--        do $x$ declare t text; begin
--          foreach t in array array['noise_logs','noise_passes','noise_minute','noise_hourly','audio_samples','peak_share_cache','weather_aside'] loop
--            if to_regclass('public.' || t) is not null then execute format('delete from public.%I where station_id = %L', t, 'bench-zero'); end if;
--          end loop; end $x$;
--   d) record the new sensor's reference-meter check for the real station (calibration.sql: add_calibration).
