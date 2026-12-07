-- HOST WANTED: show an open spot in every council district, so visitors can see the goal and offer to host.
-- A station whose status is 'recruiting' shows on the map as a dashed "Host wanted" marker. It has no readings and no simulated numbers.
-- Clicking it opens a page explaining what a host does, with a button that opens the contact form for that district. It is not counted
-- as a monitor: the green district shading, the "Active" count, the leaderboard and the exports ignore it.
--
-- ORDER:  1) publish the new index.html,  2) run Part 1 (below),  3) run Part 2 (below).
-- Part 1 is safe to run again. It only adds the 'status' column. You can paste this WHOLE file: Part 2 is a commented step.
-- The website needs no further changes; it reads the stations table when a page loads and again every 10 minutes, so new markers
-- appear on their own. Page visitors who already have the map open see them within 10 minutes.

-- ===== PART 1: the status column ====================================================================================================
alter table public.stations add column if not exists status text not null default 'active';
alter table public.stations drop constraint if exists stations_status_check;
alter table public.stations add constraint stations_status_check check (status in ('active', 'recruiting'));
grant select (status) on public.stations to anon;

-- ===== PART 2: the ten placeholder spots, District 2 to 11 (District 1 has your real monitor) ======================================
-- Each placeholder sits inside its district, shifted a little from the district's label so the two do not overlap. The positions are
-- deliberately approximate (to about 10 m). They are not addresses. Existing stations are never touched (rows with the same id are skipped).
-- (The distance column is written null::real on purpose: in a list of values, a column that is only ever null is read as text, which Postgres
-- then refuses to put into a real-number column.)
-- Copy the statement WITHOUT the leading "--" and run it once, AFTER Part 1 and AFTER the new index.html is published. (If you run it
-- before publishing, the OLD page would show these as simulated "demo" stations.)
--   insert into public.stations (id, name, address, latitude, longitude, is_active, sensor_distance_ft, status)
--   select v.id, v.name, v.address, v.latitude, v.longitude, v.is_active, v.sensor_distance_ft, v.status
--   from (values
--     ('host-d02', 'Host wanted in District 2', 'Host wanted (placeholder location)', 39.6629, -105.0293, true, null::real, 'recruiting'),
--     ('host-d03', 'Host wanted in District 3', 'Host wanted (placeholder location)', 39.7157, -105.0285, true, null::real, 'recruiting'),
--     ('host-d04', 'Host wanted in District 4', 'Host wanted (placeholder location)', 39.64, -104.8927, true, null::real, 'recruiting'),
--     ('host-d05', 'Host wanted in District 5', 'Host wanted (placeholder location)', 39.7057, -104.8907, true, null::real, 'recruiting'),
--     ('host-d06', 'Host wanted in District 6', 'Host wanted (placeholder location)', 39.6809, -104.9502, true, null::real, 'recruiting'),
--     ('host-d07', 'Host wanted in District 7', 'Host wanted (placeholder location)', 39.6885, -104.9875, true, null::real, 'recruiting'),
--     ('host-d08', 'Host wanted in District 8', 'Host wanted (placeholder location)', 39.7708, -104.8725, true, null::real, 'recruiting'),
--     ('host-d09', 'Host wanted in District 9', 'Host wanted (placeholder location)', 39.7629, -104.9638, true, null::real, 'recruiting'),
--     ('host-d10', 'Host wanted in District 10', 'Host wanted (placeholder location)', 39.7351, -104.9639, true, null::real, 'recruiting'),
--     ('host-d11', 'Host wanted in District 11', 'Host wanted (placeholder location)', 39.8555, -104.6657, true, null::real, 'recruiting')
--   ) as v(id, name, address, latitude, longitude, is_active, sensor_distance_ft, status)
--   where not exists (select 1 from public.stations s where s.id = v.id);

-- ===== WHEN A HOST SIGNS UP =========================================================================================================
-- Turn the placeholder into a real station: add the real station, link the Pi, then delete the placeholder (District 4 as the example).
--   insert into public.stations (id, name, address, latitude, longitude, is_active, sensor_distance_ft)
--   values ('meter-05', 'Name here', 'Block-level address, Denver, CO', 39.7000, -104.9500, true, 50);
--   update public.devices set station_id = 'meter-05' where hardware_serial = '<serial from the Pi>';
--   delete from public.stations where id = 'host-d04';
-- Or keep the placeholder's row: change its name, address and position, and set status = 'active':
--   update public.stations set name = 'Name here', address = 'Block-level address', latitude = 39.7000, longitude = -104.9500, status = 'active', sensor_distance_ft = 50 where id = 'host-d04';
--
-- To take the open spots off the map:  update public.stations set is_active = false where status = 'recruiting';
-- To remove them for good:             delete from public.stations where status = 'recruiting';
-- To see what visitors can see:        select id, name, status from public.stations where is_active order by id;
