-- WHICH CODE AND SENSOR PRODUCED THE READINGS: devices.code_version and the device_history table.
--
-- WHY: readings carry no code or rule version. Until now a reading's rule could only be found from its date in the data
-- dictionary's change log, which fails when two meters run different code on the same day, and said nothing about the setup
-- (which Pi, which sensor, which calibration). This keeps one short row each time any of those changes on a meter, so any
-- reading can be traced by its station and time. Nothing is added to the readings themselves.
--
-- WHAT IT ADDS:
--   devices.code_version   the git version of the meter code that is running (for example 'cb5244d'; '-dirty' = edited on the
--                          Pi). Empty for a meter on code that does not report it yet.
--   device_history         private table: when, which Pi, its station, code version, sensor model and ID, calibration id.
--                          A row is written only when one of those changes (a few rows a month, not one per check-in).
--                          Read by: the owner in the SQL editor, and research exports. The site does not read it.
--   device_seen()          re-created: identical to the version in devices_sensor_model.sql plus code_version.
--
-- Times are when the database HEARD of the change: normally within 5 minutes of a restart, later if the meter was offline.
-- History starts when this file is run; earlier readings are still dated by the data dictionary's change log.
--
-- Which setup recorded a station's readings (run any time):
--   select seen_at at time zone 'America/Denver' as since, station_id, code_version, sensor_model, sensor_uid, cal_id,
--          hardware_serial from public.device_history order by station_id, seen_at;
--
-- WHAT TO RUN, AND IN WHAT ORDER: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again. Run it
-- AFTER devices_sensor_model.sql (it replaces that file's device_seen). If devices_sensor_model.sql or an earlier file that
-- re-creates device_seen is run again later, run this one again after it (whats_installed.sql flags it).
-- Database first, then the meters (bash update.sh): a meter on older code keeps working and shows no code version.

alter table public.devices add column if not exists code_version text;
comment on column public.devices.code_version is 'Git version of the meter code running on this Pi, as it last reported it.';

create table if not exists public.device_history (
  id              bigint generated always as identity primary key,
  seen_at         timestamptz not null default now(),
  hardware_serial text not null,
  station_id      text,
  code_version    text,
  sensor_model    text,
  sensor_uid      text,
  cal_id          bigint
);
create index if not exists device_history_serial_idx on public.device_history (hardware_serial, id desc);
alter table public.device_history enable row level security;
select public.grant_api_access('public.device_history');          -- private: only the secret key by default
revoke all on table public.device_history from anon, authenticated;   -- also drop any default grant

-- Writes a history row when the setup differs from the last one recorded for this Pi. An empty sensor model or ID means "not
-- read yet" (just after a restart), so the last known one is carried over. A failure here never blocks a meter's check-in.
create or replace function public._record_device_history()
returns trigger
language plpgsql security definer
set search_path = public, pg_temp
as $fn$
declare
  prev    public.device_history;
  v_model text;
  v_uid   text;
begin
  begin
    select * into prev from public.device_history where hardware_serial = new.hardware_serial order by id desc limit 1;
    v_model := coalesce(new.sensor_model, prev.sensor_model);
    v_uid   := coalesce(new.sensor_uid, prev.sensor_uid);
    if prev.id is null
       or (new.station_id, new.code_version, v_model, v_uid, new.cal_id_applied)
          is distinct from (prev.station_id, prev.code_version, prev.sensor_model, prev.sensor_uid, prev.cal_id) then
      insert into public.device_history (hardware_serial, station_id, code_version, sensor_model, sensor_uid, cal_id)
      values (new.hardware_serial, new.station_id, new.code_version, v_model, v_uid, new.cal_id_applied);
    end if;
  exception when others then
    raise warning 'device_history not written: %', sqlerrm;
  end;
  return null;
end
$fn$;
revoke all on function public._record_device_history() from public;

drop trigger if exists devices_history on public.devices;
create trigger devices_history
  after insert or update of station_id, code_version, sensor_model, sensor_uid, cal_id_applied on public.devices
  for each row execute function public._record_device_history();

-- A starting row for every Pi already known.
insert into public.device_history (hardware_serial, station_id, code_version, sensor_model, sensor_uid, cal_id)
select d.hardware_serial, d.station_id, d.code_version, d.sensor_model, d.sensor_uid, d.cal_id_applied
  from public.devices d
 where not exists (select 1 from public.device_history h where h.hardware_serial = d.hardware_serial);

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
      bands_mode           = case when p_health ? 'bands_mode' then left(p_health->>'bands_mode', 12) else bands_mode end,
      -- not kept from before on purpose: a meter rolled back to code that does not report it must show as unknown, not as the newer version
      code_version         = left(p_health->>'code_version', 40)
    where hardware_serial = d.hardware_serial;
  end if;
end
$fn$;

revoke all on function public.device_seen(text, jsonb) from public;
grant execute on function public.device_seen(text, jsonb) to anon, authenticated, service_role;
