-- Restarts on the devices table: when the Pi last booted, when the monitor last started, the last time the service
-- watchdog had to restart it (and why), and how often the sound sensor has been power-cycled.
-- main.py sends these with its "alive" message (devices.last_seen), every DEVICE_SEEN_SECONDS (default 5 minutes).
-- Until this is run the database simply ignores them, so main.py can be updated first. Safe to run more than once.
--
-- Columns
--   booted_at              when the Pi last booted. A new value you didn't cause = a reboot by the hardware watchdog,
--                          the network check (about 30 minutes offline), or a power cut.
--   monitor_started_at     when main.py last started. Newer than booted_at = the monitor restarted without a reboot
--                          (an update, the service watchdog, or a crash).
--   last_watchdog_at       the last time the service watchdog restarted the monitor (from the Pi's restarts.log)
--   last_watchdog_reason   why, e.g. "sensor loop stuck for 131 s" or "worker thread(s) stopped: push"
--   sensor_power_cycles    times the sensor was switched off and on since the monitor last started
--                          (only on a meter with SENSOR_POWER_GPIO set)

alter table public.devices add column if not exists booted_at timestamptz;
alter table public.devices add column if not exists monitor_started_at timestamptz;
alter table public.devices add column if not exists last_watchdog_at timestamptz;
alter table public.devices add column if not exists last_watchdog_reason text;
alter table public.devices add column if not exists sensor_power_cycles integer;

-- Same function as in device_auth.sql, plus the new columns. A field the Pi didn't send leaves its column as it was,
-- so a meter running older code doesn't blank them.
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
      sensor_power_cycles  = case when p_health ? 'sensor_power_cycles' then (p_health->>'sensor_power_cycles')::integer else sensor_power_cycles end
    where hardware_serial = d.hardware_serial;
  end if;
end
$fn$;

-- create or replace keeps the existing grants, but re-state them so this file works on its own too
revoke all on function public.device_seen(text, jsonb) from public;
grant execute on function public.device_seen(text, jsonb) to anon, authenticated, service_role;

-- Quick look at every Pi (run any time):
-- select station_id, last_seen, booted_at, monitor_started_at, last_watchdog_at, last_watchdog_reason, sensor_power_cycles
--   from public.devices order by station_id;
