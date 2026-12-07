-- Sound sensor status per meter (devices.sensor_ok, sensor_bad_since, sensor_last_fail, sensor_reconnects, sensor_last_bad_from,
-- sensor_last_bad_to), sent with each meter's alive message (every 5 minutes).
--
-- Why: when a meter's sensor stops giving valid readings (meter-01 on many mornings in Nov 2026: the Pi stays online but the sensor
-- reads all zeros for up to two hours), the reason was only in the Pi's own log. With this, the database says when the spell began
-- and what the sensor sent back, so it can be read without logging in to the Pi.
--
-- WHAT TO RUN, AND IN WHAT ORDER: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again.
-- Run it AFTER wifi_signal.sql (it re-creates device_seen with the sensor fields added to the version in that file).
-- When several parts change: database (this file), then meters (bash update.sh), then the website (nothing changes there).
-- A meter on the new code before this file is run keeps working (the database ignores fields it has no column for); a meter on
-- the old code leaves these columns as they are.
--
-- Columns
--   sensor_ok             the sensor gave a valid reading in the latest second the meter checked (false while starting up, too)
--   sensor_bad_since      when the current spell of no valid readings began (UTC); empty while the sensor is reading. A spell
--                         counts once it lasts 10 seconds (the meter's first reconnect), from its first failed second.
--   sensor_last_fail      the latest failed read: the raw bytes, e.g. "raw [0, 0, 0, 0, 0, 0] (dBA and dBC invalid)" (the sensor
--                         answers but says its readings aren't valid), or an I2C error (wiring or bus). Kept after it recovers.
--   sensor_reconnects     reconnects so far in the current spell (one about every 20 s)
--   sensor_last_bad_from / sensor_last_bad_to   the latest finished spell

alter table public.devices add column if not exists sensor_ok boolean;
alter table public.devices add column if not exists sensor_bad_since timestamptz;
alter table public.devices add column if not exists sensor_last_fail text;
alter table public.devices add column if not exists sensor_reconnects integer;
alter table public.devices add column if not exists sensor_last_bad_from timestamptz;
alter table public.devices add column if not exists sensor_last_bad_to timestamptz;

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
      sensor_last_bad_to   = case when p_health ? 'sensor_last_bad_to' then (p_health->>'sensor_last_bad_to')::timestamptz else sensor_last_bad_to end
    where hardware_serial = d.hardware_serial;
  end if;
end
$fn$;

revoke all on function public.device_seen(text, jsonb) from public;
grant execute on function public.device_seen(text, jsonb) to anon, authenticated, service_role;

-- Quick look (run any time): is each meter's sensor reading, and if not, since when and what it sends back?
-- select station_id, last_seen, sensor_ok, sensor_bad_since at time zone 'America/Denver' as bad_since_denver, sensor_last_fail,
--        sensor_reconnects, sensor_last_bad_from at time zone 'America/Denver' as last_spell_from,
--        sensor_last_bad_to at time zone 'America/Denver' as last_spell_to
-- from public.devices where role = 'meter' order by station_id;
