-- Wi-Fi signal strength per meter (devices.wifi_signal_dbm, wifi_signal_min_dbm).
--
-- WHAT TO RUN, AND IN WHAT ORDER: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again.
-- Run it AFTER calibration.sql (it re-creates device_seen with the Wi-Fi fields added to the version in that file).
-- When several parts change: database (this file), then meters (bash update.sh), then the website (nothing changes there).
-- A meter on the new code before this file is run keeps working; the Wi-Fi numbers appear once this file has been run.
--
-- Columns
--   wifi_signal_dbm      the Wi-Fi signal the meter sees at its last message, in dBm (about -30 very strong ... -90 unusable)
--   wifi_signal_min_dbm  the weakest reading since the message before (sampled once a minute)
-- Rough guide: -67 or stronger is solid, -67 to -75 is OK but watch it, weaker than -75 will drop out.
-- Nothing about the network's name or address is sent.

alter table public.devices add column if not exists wifi_signal_dbm integer;
alter table public.devices add column if not exists wifi_signal_min_dbm integer;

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
      wifi_signal_min_dbm  = case when p_health ? 'wifi_signal_min_dbm' then (p_health->>'wifi_signal_min_dbm')::integer else wifi_signal_min_dbm end
    where hardware_serial = d.hardware_serial;
  end if;
end
$fn$;

revoke all on function public.device_seen(text, jsonb) from public;
grant execute on function public.device_seen(text, jsonb) to anon, authenticated, service_role;

-- Quick look at every Pi, weakest signal first (run any time):
-- select station_id, last_seen, wifi_signal_dbm, wifi_signal_min_dbm from public.devices order by wifi_signal_min_dbm nulls last;
