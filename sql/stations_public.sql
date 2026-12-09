-- Lets the public site read the station list from Supabase, and adds a per-station sensor distance.
-- Run in the Supabase SQL editor. Safe to re-run.

-- 1) Distance from the sensor's microphone to the center of the nearest travel lane, in feet.
--    NULL means "not measured yet": the site says so instead of guessing.
alter table public.stations
  add column if not exists sensor_distance_ft real;

alter table public.stations
  drop constraint if exists stations_sensor_distance_ft_check;
alter table public.stations
  add constraint stations_sensor_distance_ft_check
  check (sensor_distance_ft is null or (sensor_distance_ft >= 5 and sensor_distance_ft <= 500));

comment on column public.stations.sensor_distance_ft is
  'Feet from the sensor microphone to the center of the nearest travel lane. Used in reports and on the site.';

-- 1b) status: 'active' is a real monitor; 'recruiting' is an open spot waiting for a host (see stations_host_wanted.sql).
alter table public.stations add column if not exists status text not null default 'active';
alter table public.stations drop constraint if exists stations_status_check;
alter table public.stations add constraint stations_status_check check (status in ('active', 'recruiting'));

-- 2) The public (anon) key may read ACTIVE stations, and only these columns.
--    `address` is shown on the map and in reports, so for a host's home use a block-level address
--    (for example "1200 Federal Blvd"), not the exact house.
alter table public.stations enable row level security;

drop policy if exists "public can read active stations" on public.stations;
create policy "public can read active stations"
  on public.stations for select
  to anon
  using (is_active is true);

revoke all on public.stations from anon;
grant select (id, name, address, latitude, longitude, is_active, sensor_distance_ft, status)
  on public.stations to anon;

-- The Pis use the secret key, which is not affected by any of this.

-- 3) Fill in distances (measure from the mic to the middle of the nearest lane; nearest 5 ft is fine):
--   update public.stations set sensor_distance_ft = 50 where id = 'meter-01';

-- Adding a new sensor is now two statements and no code changes:
--   insert into public.stations (id, name, address, latitude, longitude, is_active, sensor_distance_ft)
--   values ('meter-05', 'Name here', '1200 Federal Blvd, Denver, CO 80211', 39.7600, -105.0250, true, 50);
--   update public.devices set station_id = 'meter-05' where hardware_serial = '<serial from the Pi>';

-- Check what the public key can see (run with the anon key, or trust the site):
--   select id, name, sensor_distance_ft from public.stations where is_active;
