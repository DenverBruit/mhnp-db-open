-- Which sound sensor each meter has, and what it records with it: devices.sensor_model and devices.bands_mode.
--
-- WHY: a Pi reads its sensor's VERSION register every time it opens it (legacy or Oct), and with the new Pi code it switches Oct
-- band recording on by itself (nothing to set in .env). The database never heard which sensor that was: this file lets each meter
-- say so in its alive message (every 5 minutes), so you can see from the database which stations are Oct, whether a swapped
-- sensor was noticed, and whether a meter is recording the series, without logging in to the Pi. It replaces the idea of
-- guessing a "sensor model" from whether a pass has band rows (an Oct sensor with bands off has none).
--
-- WHAT IT ADDS (nothing existing changes):
--   devices.sensor_model   'legacy', 'Oct' or 'unknown 0xNN' (a sensor whose VERSION the Pi doesn't know); as of the meter's latest
--                          start of the sensor. Empty for a Pi on older code.
--   devices.bands_mode     'off' (legacy or unknown sensor, or OCT_BANDS=0), 'peaks' (the 27 bands at each pass's dBA and dBC
--                          peaks) or 'series' (every band reading of each pass, OCT_SERIES=1). Empty until the sensor has opened.
--   device_seen()          re-created: identical to the version in devices_sensor_status.sql plus these two fields. A health
--                          report without them (an older Pi) leaves them as they were. Both columns are private to the API
--                          like the rest of devices' health fields (devices is not readable through the public API).
--
-- Quick look (run any time):
--   select station_id, sensor_model, bands_mode, sensor_uid, last_seen from public.devices where role = 'meter' order by 1;
--
-- WHAT TO RUN, AND IN WHAT ORDER: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again. Run it AFTER
-- devices_sensor_status.sql (it replaces that file's device_seen). If devices_sensor_status.sql (or any earlier file that
-- re-creates device_seen) is run again later, run this one again after it (whats_installed.sql flags it).
-- Database first, then the meters (bash update.sh): a meter on the new code before this file is run keeps working; the two fields
-- are ignored until then.

alter table public.devices add column if not exists sensor_model text;
alter table public.devices add column if not exists bands_mode text;
comment on column public.devices.sensor_model is 'Sound sensor model the meter read from its VERSION register: legacy, Oct, or unknown 0xNN.';
comment on column public.devices.bands_mode is 'Oct band recording on this meter: off, peaks (27 bands at the dBA and dBC peaks) or series (every reading of each pass).';

create or replace function public.device_seen(p_token text, p_health jsonb default null)
returns void
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  d public.devices := public._device_from_token(p_token);
begin
  if p_health is null or p_health = '{}'::jsonb then
    update public.devices set last_seen = now() where hardware_serial = d.hardware_serial;
  else
    update public.devices set
      last_seen            = now(),
      cpu_temp_c           = (p_health->>'cpu_temp_c')::real,
      cpu_temp_max_c       = (p_health->>'cpu_temp_max_c')::real,
      throttled            = left(p_health->>'throttled', 16),
      throttled_now        = (p_health->>'throttled_now')::boolean,
      throttled_since_boot = (p_health->>'throttled_since_boot')::boolean,
      fan_on               = (p_health->>'fan_on')::boolean,
      booted_at            = case when p_health ? 'booted_at' then (p_health->>'booted_at')::timestamptz else booted_at end,
      monitor_started_at   = case when p_health ? 'monitor_started_at' then (p_health->>'monitor_started_at')::timestamptz else monitor_started_at end,
      last_watchdog_at     = case when p_health ? 'last_watchdog_at' then (p_health->>'last_watchdog_at')::timestamptz else last_watchdog_at end,
      last_watchdog_reason = case when p_health ? 'last_watchdog_reason' then left(p_health->>'last_watchdog_reason', 200) else last_watchdog_reason end,
      sensor_power_cycles  = case when p_health ? 'sensor_power_cycles' then (p_health->>'sensor_power_cycles')::integer else sensor_power_cycles end,
      cal_dba_applied      = case when p_health ? 'cal_dba' then (p_health->>'cal_dba')::real else cal_dba_applied end,
      cal_dbc_applied      = case when p_health ? 'cal_dbc' then (p_health->>'cal_dbc')::real else cal_dbc_applied end,
      cal_id_applied       = case when p_health ? 'cal_id' then (p_health->>'cal_id')::bigint else cal_id_applied end,
      cal_source           = case when p_health ? 'cal_source' then left(p_health->>'cal_source', 16) else cal_source end,
      sensor_uid           = case when p_health ? 'sensor_uid' then left(p_health->>'sensor_uid', 32) else sensor_uid end,
      wifi_signal_dbm      = case when p_health ? 'wifi_signal_dbm' then (p_health->>'wifi_signal_dbm')::integer else wifi_signal_dbm end,
      wifi_signal_min_dbm  = case when p_health ? 'wifi_signal_min_dbm' then (p_health->>'wifi_signal_min_dbm')::integer else wifi_signal_min_dbm end,
      sensor_ok            = case when p_health ? 'sensor_ok' then (p_health->>'sensor_ok')::boolean else sensor_ok end,
      sensor_bad_since     = case when p_health ? 'sensor_bad_since' then (p_health->>'sensor_bad_since')::timestamptz else sensor_bad_since end,
      sensor_last_fail     = case when p_health ? 'sensor_last_fail' then left(p_health->>'sensor_last_fail', 120) else sensor_last_fail end,
      sensor_reconnects    = case when p_health ? 'sensor_reconnects' then (p_health->>'sensor_reconnects')::integer else sensor_reconnects end,
      sensor_last_bad_from = case when p_health ? 'sensor_last_bad_from' then (p_health->>'sensor_last_bad_from')::timestamptz else sensor_last_bad_from end,
      sensor_last_bad_to   = case when p_health ? 'sensor_last_bad_to' then (p_health->>'sensor_last_bad_to')::timestamptz else sensor_last_bad_to end,
      sensor_model         = case when p_health ? 'sensor_model' then left(p_health->>'sensor_model', 24) else sensor_model end,
      bands_mode           = case when p_health ? 'bands_mode' then left(p_health->>'bands_mode', 12) else bands_mode end
    where hardware_serial = d.hardware_serial;
  end if;
end
$fn$;

revoke all on function public.device_seen(text, jsonb) from public;
grant execute on function public.device_seen(text, jsonb) to anon, authenticated, service_role;
