-- PER-METER CALIBRATION: each meter's correction (dBA and dBC offsets) lives here, not in the code.
-- Every Pi runs the same main.py. When it asks the database "which station am I?" (device_station, at start-up and every
-- 10 minutes), the answer now also carries THAT Pi's active calibration. The Pi adds the offsets to every reading
-- (events, passes, minute summaries, the live view) and reports back what it applied (devices.cal_*).
--
-- Safe to run more than once. Change order: run this file BEFORE updating the Pis (older Pis simply ignore the extra field).
--
-- ===== DAY TO DAY (SQL editor) ==========================================================================================
--
--   After a reference-meter check, record it (it starts as a draft: nothing changes on the meter yet):
--     select public.add_calibration('meter-01', -1.4, 0.0, '2026-10-31', 'Traffic 36 min A / 80 min C vs REED R8080');
--     -> returns the new calibration id
--
--   Turn it on (the meter picks it up within about 10 minutes; any earlier active one for that meter is retired):
--     select public.activate_calibration(<id>);
--
--   Turn a meter's correction off (back to raw readings):
--     select public.clear_calibration('meter-01');
--
--   See every meter: what's active and what each Pi says it's applying:
--     select * from public.calibration_status;
--
--   History (every check ever recorded, newest first):
--     select * from public.meter_calibrations order by created_at desc;
--
--   To show "checked, no correction needed" on the site, record and activate a 0 / 0 calibration:
--     select public.activate_calibration(public.add_calibration('meter-02', 0, 0, '2026-11-15', 'traffic vs REED'));
--
-- Calibrations belong to the METER (its Pi, devices.hardware_serial), not the site: if a meter moves, its correction moves
-- with it. Functions take a station id (e.g. 'meter-01') or a Pi serial. If the row has a sensor_uid and the Pi finds a
-- different sensor attached (a swapped sensor), the Pi ignores the correction and says so, until the new sensor is checked.
-- Offsets are limited to -5..+5 dB; anything bigger means something is wrong with the meter, not a calibration.
-- ========================================================================================================================

-- ===== PART 1: the history table ========================================================================================
create table if not exists public.meter_calibrations (
  id              bigint generated always as identity primary key,
  hardware_serial text not null references public.devices(hardware_serial) on delete cascade,
  station_id      text,                                   -- where the check was done (for the record)
  sensor_uid      text,                                   -- the sensor's unique ID at the time (optional; guards against swaps)
  dba_offset      real not null default 0 check (dba_offset between -5 and 5),
  dbc_offset      real not null default 0 check (dbc_offset between -5 and 5),
  status          text not null default 'draft' check (status in ('draft', 'active', 'retired')),
  measured_on     date,
  reference       text default 'REED R8080, NIST-traceable (cal. 2026-10-20, due 2027-10-20)',
  method          text,
  notes           text,
  created_at      timestamptz not null default now(),
  activated_at    timestamptz,
  retired_at      timestamptz
);

-- At most one active calibration per meter.
create unique index if not exists meter_calibrations_one_active
  on public.meter_calibrations (hardware_serial) where status = 'active';

-- Private: only the owner (SQL editor) and the security-definer functions below touch it.
alter table public.meter_calibrations enable row level security;
revoke all on public.meter_calibrations from anon, authenticated;

-- What each Pi says it is applying (sent with its "alive" message every 5 minutes).
alter table public.devices add column if not exists cal_dba_applied real;
alter table public.devices add column if not exists cal_dbc_applied real;
alter table public.devices add column if not exists cal_id_applied  bigint;
alter table public.devices add column if not exists cal_source      text;   -- database / env / none / ignored
alter table public.devices add column if not exists sensor_uid      text;   -- the sensor the Pi currently sees

-- ===== PART 2: owner functions (SQL editor only) ========================================================================
-- Accepts a station id ('meter-01') or a Pi serial.
create or replace function public._calibration_serial(p_meter text)
returns text
language plpgsql stable security definer
set search_path = public, pg_temp
as $fn$
declare s text;
begin
  select hardware_serial into s from public.devices where hardware_serial = p_meter;
  if s is null then
    select hardware_serial into s from public.devices where station_id = p_meter order by last_seen desc nulls last limit 1;
  end if;
  if s is null then
    raise exception 'No Pi found for %: use a station id that has a Pi assigned, or the Pi''s serial', p_meter;
  end if;
  return s;
end
$fn$;

create or replace function public.add_calibration(p_meter text, p_dba_offset real, p_dbc_offset real,
                                                  p_measured_on date default current_date, p_method text default null,
                                                  p_notes text default null, p_sensor_uid text default null)
returns bigint
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  s text := public._calibration_serial(p_meter);
  new_id bigint;
begin
  insert into public.meter_calibrations (hardware_serial, station_id, sensor_uid, dba_offset, dbc_offset, measured_on, method, notes)
  select s, d.station_id, coalesce(p_sensor_uid, d.sensor_uid), p_dba_offset, p_dbc_offset, p_measured_on, p_method, p_notes
    from public.devices d where d.hardware_serial = s
  returning id into new_id;
  return new_id;
end
$fn$;

create or replace function public.activate_calibration(p_id bigint)
returns text
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare c public.meter_calibrations;
begin
  select * into c from public.meter_calibrations where id = p_id;
  if not found then raise exception 'No calibration with id %', p_id; end if;
  update public.meter_calibrations set status = 'retired', retired_at = now()
   where hardware_serial = c.hardware_serial and status = 'active' and id <> p_id;
  update public.meter_calibrations set status = 'active', activated_at = now(), retired_at = null where id = p_id;
  return format('Calibration %s is active for Pi %s (%s): dBA %s, dBC %s. The meter picks it up within about 10 minutes.',
                p_id, c.hardware_serial, coalesce(c.station_id, 'no station'),
                to_char(c.dba_offset, 'SG0.0'), to_char(c.dbc_offset, 'SG0.0'));
end
$fn$;

create or replace function public.clear_calibration(p_meter text)
returns text
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  s text := public._calibration_serial(p_meter);
  n int;
begin
  update public.meter_calibrations set status = 'retired', retired_at = now() where hardware_serial = s and status = 'active';
  get diagnostics n = row_count;
  return case when n = 0 then format('Pi %s had no active calibration.', s)
              else format('Calibration turned off for Pi %s. It returns to raw readings within about 10 minutes.', s) end;
end
$fn$;

revoke all on function public._calibration_serial(text) from public, anon, authenticated;
revoke all on function public.add_calibration(text, real, real, date, text, text, text) from public, anon, authenticated;
revoke all on function public.activate_calibration(bigint) from public, anon, authenticated;
revoke all on function public.clear_calibration(text) from public, anon, authenticated;

-- One row per Pi: the active correction next to what the Pi reports it is applying.
create or replace view public.calibration_status as
select d.station_id,
       d.hardware_serial,
       c.id            as active_id,
       c.dba_offset    as active_dba,
       c.dbc_offset    as active_dbc,
       c.measured_on,
       d.cal_source,
       d.cal_id_applied,
       d.cal_dba_applied,
       d.cal_dbc_applied,
       d.sensor_uid,
       d.last_seen,
       case
         when d.cal_source is null                                       then 'Pi not reporting yet (older main.py?)'
         when d.cal_source = 'env'                                        then 'Pi uses its own .env values (overrides the database)'
         when d.cal_source = 'ignored'                                    then 'Pi ignored the correction (sensor changed?): check the log'
         when c.id is null and coalesce(d.cal_id_applied, 0) = 0          then 'OK: no correction'
         when c.id is not distinct from d.cal_id_applied                  then 'OK: applied'
         else 'waiting for the Pi to pick it up (up to ~10 min)'
       end as status
  from public.devices d
  left join public.meter_calibrations c on c.hardware_serial = d.hardware_serial and c.status = 'active';
-- (A plain view runs with its owner's rights; keep it away from the public API.)
revoke all on public.calibration_status from anon, authenticated;

-- ===== PART 3: the Pi's functions now carry calibration =================================================================
-- device_station: same answer as before, plus "calibration" (null when none is active).
create or replace function public.device_station(p_token text)
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $fn$
declare
  d public.devices := public._device_from_token(p_token);
  s jsonb;
  cal jsonb;
begin
  if d.station_id is not null then
    select to_jsonb(st) into s from public.stations st where st.id = d.station_id;
  end if;
  select jsonb_build_object('id', c.id, 'dba_offset', c.dba_offset, 'dbc_offset', c.dbc_offset,
                            'sensor_uid', c.sensor_uid, 'measured_on', c.measured_on)
    into cal
    from public.meter_calibrations c
   where c.hardware_serial = d.hardware_serial and c.status = 'active';
  return jsonb_build_object('hardware_serial', d.hardware_serial, 'station_id', d.station_id, 'station', s,
                            'calibration', cal);
end
$fn$;

-- device_seen: same as before, plus what the Pi is applying and which sensor it sees.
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
      sensor_uid           = case when p_health ? 'sensor_uid' then left(p_health->>'sensor_uid', 32) else sensor_uid end
    where hardware_serial = d.hardware_serial;
  end if;
end
$fn$;

revoke all on function public.device_station(text) from public;
revoke all on function public.device_seen(text, jsonb) from public;
grant execute on function public.device_station(text) to anon, authenticated, service_role;
grant execute on function public.device_seen(text, jsonb) to anon, authenticated, service_role;

-- ===== PART 4: placeholder from the Oct 31 2026 REED check (a DRAFT: not applied until activated) ======================
-- meter-01, old sensor in the membrane + pinhole box. Real traffic: dBA +1.4 high (36 min), dBC 0.0 (80 min).
insert into public.meter_calibrations (hardware_serial, station_id, dba_offset, dbc_offset, measured_on, method, notes)
select d.hardware_serial, 'meter-01', -1.4, 0.0, date '2026-10-31',
       'Real traffic vs REED R8080 beside the box: 36 min A-weighted, 80 min C-weighted, per-minute Leq',
       'Placeholder. Old sensor in membrane + pinhole box; pink/brown speaker tests inconclusive (placement). See claude/meter-01-reed-calibration.md.'
  from public.devices d
 where d.station_id = 'meter-01'
   and not exists (select 1 from public.meter_calibrations c where c.station_id = 'meter-01' and c.measured_on = date '2026-10-31');

-- ===== PART 5: what the website and researchers can read (public, no Pi serials or sensor ids) =========================
-- station_checks(): each monitor's correction in use now. The station panel shows "Checked against a reference meter"
--   with the date for any monitor listed here (a 0 / 0 calibration = checked, no correction needed).
-- calibration_history(): every correction ever applied, with when it was switched on and off (data dictionary, Calibration).
-- Drafts are never shown.
create or replace function public.station_checks()
returns table (station_id text, checked_on date, corrected boolean, dba_offset real, dbc_offset real,
               applied_since timestamptz, reference text, method text)
language sql stable security definer
set search_path = public, pg_temp
as $fn$
  select d.station_id, c.measured_on,
         (abs(c.dba_offset) >= 0.05 or abs(c.dbc_offset) >= 0.05),
         c.dba_offset, c.dbc_offset, c.activated_at, c.reference, c.method
    from public.meter_calibrations c
    join public.devices d on d.hardware_serial = c.hardware_serial
   where c.status = 'active' and d.station_id is not null
   order by d.station_id;
$fn$;

create or replace function public.calibration_history()
returns table (station_id text, checked_on date, dba_offset real, dbc_offset real, status text,
               applied_from timestamptz, applied_until timestamptz, reference text, method text)
language sql stable security definer
set search_path = public, pg_temp
as $fn$
  select c.station_id, c.measured_on, c.dba_offset, c.dbc_offset, c.status, c.activated_at, c.retired_at, c.reference, c.method
    from public.meter_calibrations c
   where c.status in ('active', 'retired') and c.activated_at is not null
   order by c.station_id, c.activated_at;
$fn$;

revoke all on function public.station_checks() from public;
revoke all on function public.calibration_history() from public;
grant execute on function public.station_checks() to anon, authenticated, service_role;
grant execute on function public.calibration_history() to anon, authenticated, service_role;
