-- Pi health on the devices table: CPU temperature, firmware throttle flags and fan state.
-- main.py sends these with its "alive" message (devices.last_seen), every DEVICE_SEEN_SECONDS (default 5 minutes).
-- Until this is run, main.py notices the missing columns and keeps sending last_seen alone. Safe to run more than once.
--
-- Columns
--   cpu_temp_c            CPU temperature at the last message, in C
--   cpu_temp_max_c        hottest reading (sampled once a minute) since the message before
--   throttled             raw `vcgencmd get_throttled` value, e.g. 0x0 (all good) or 0x50005
--   throttled_now         under-voltage, capped or throttled right now
--   throttled_since_boot  any of those has happened since the Pi last booted
--   fan_on                the gpio-fan overlay has the fan on (null: no switchable fan detected)

alter table public.devices add column if not exists cpu_temp_c real;
alter table public.devices add column if not exists cpu_temp_max_c real;
alter table public.devices add column if not exists throttled text;
alter table public.devices add column if not exists throttled_now boolean;
alter table public.devices add column if not exists throttled_since_boot boolean;
alter table public.devices add column if not exists fan_on boolean;

-- If the Pis use a key that may only update named columns of devices (a column-level grant), let it update these too.
-- Check first:  select grantee, privilege_type, column_name from information_schema.column_privileges
--               where table_schema = 'public' and table_name = 'devices' and privilege_type = 'UPDATE';
-- If that lists last_seen for the Pis' role (often anon), uncomment and run:
-- grant update (cpu_temp_c, cpu_temp_max_c, throttled, throttled_now, throttled_since_boot, fan_on)
--   on public.devices to anon;

-- Quick look at every Pi (run any time):
-- select station_id, last_seen, cpu_temp_c, cpu_temp_max_c, fan_on, throttled_now, throttled_since_boot, throttled
--   from public.devices order by station_id;
