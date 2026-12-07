-- STATIONS CORRIDOR: show each monitor by the street it is on ("Federal Blvd"), not by its address.
--
-- WHY: the public key could read stations.address, latitude and longitude, and the site showed them, so the exact address of a host's
-- property was public. The project's aim is to highlight corridors, not individual addresses. This keeps the exact address in the
-- database, private (the Pi needs it to file 311 reports, and it uses the secret key, which is not affected), and gives the public
-- key a `corridor` label instead.
--
-- RUN IT IN THREE STEPS, IN THIS ORDER (each is safe on its own; paste one part at a time):
--   PART 1  now. Adds the corridor label. Nothing visible changes yet.
--   (publish the new index.html. It reads `corridor`, and still works if PART 1 has not been run.)
--   PART 2  after the new page is live. Stops the public key reading the exact address.
--   PART 3  optional. Moves the public map pins to about a city block, and keeps the exact ones privately.

-- ======================================== PART 1: add the corridor label ===================================================
alter table public.stations add column if not exists corridor text;

-- Fill it from the address: the street name without the house number, city or zip (1234 Federal Blvd, Denver, CO 80211 -> Federal Blvd).
-- Check the result below and edit any label you want worded differently, for example: update public.stations set corridor = 'Federal Blvd' where id = 'meter-01';
update public.stations
   set corridor = nullif(btrim(regexp_replace(split_part(address, ',', 1), '^\d+[A-Za-z]?(-\d+)?\s+', '')), '')
 where corridor is null and address is not null;

-- A station added later gets its label the same way, so the public never sees a blank one.
create or replace function public.stations_set_corridor()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.corridor is null and new.address is not null then
    new.corridor := nullif(btrim(regexp_replace(split_part(new.address, ',', 1), '^\d+[A-Za-z]?(-\d+)?\s+', '')), '');
  end if;
  return new;
end
$$;

drop trigger if exists stations_set_corridor on public.stations;
create trigger stations_set_corridor
  before insert or update of address, corridor on public.stations
  for each row execute function public.stations_set_corridor();

grant select (corridor) on public.stations to anon;
notify pgrst, 'reload schema';

-- Look at the labels (run this on its own; every row should read as a street, never an address):
--   select id, name, corridor from public.stations order by id;


-- ======================================== PART 2: hide the exact address from the public key ================================
-- Run this only AFTER the new index.html is published: the old page asks for `address`, and would lose its station list without it.
-- The Pis are not affected (they read stations with the secret key).

revoke select (address) on public.stations from anon;

-- Check: this should now fail with "permission denied", which is what you want. Run it on its own:
--   set role anon; select address from public.stations limit 1; reset role;


-- ======================================== PART 3 (optional): move the public pins to about a city block ======================
-- A pin at full precision sits on the building. This keeps the exact position in two private columns (the public key has no right to
-- read them), then rounds the public pin to 3 decimals, which is about 100 m. Look at the map afterwards: each pin should still be on
-- its street, and council districts are worked out from the pin, so a monitor near a district boundary could change district.
-- Run it ONCE (running it again would round the already-rounded values and overwrite nothing important, but the exact copy is kept only the first time).

alter table public.stations add column if not exists exact_latitude double precision;
alter table public.stations add column if not exists exact_longitude double precision;

update public.stations
   set exact_latitude = latitude, exact_longitude = longitude
 where exact_latitude is null and latitude is not null and longitude is not null;

update public.stations
   set latitude = round(exact_latitude::numeric, 3), longitude = round(exact_longitude::numeric, 3)
 where exact_latitude is not null and exact_longitude is not null;

notify pgrst, 'reload schema';

-- To undo PART 3:  update public.stations set latitude = exact_latitude, longitude = exact_longitude where exact_latitude is not null;
