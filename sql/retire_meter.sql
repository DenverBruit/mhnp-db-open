-- RETIRE A METER: one statement for the database half of "a monitor was lost, stolen or taken down".
-- (Dec 1 2026. The host agreement promises we cut a missing monitor off within a day of hearing about it.)
--
-- What to run, in what order: paste the WHOLE file into the Supabase SQL editor and run it once (safe to run again; it changes
-- nothing until you call retire_meter). Nothing else changes: not the meters, not the website.
--
-- What retire_meter('meter-05') does:
--   * cuts off every Pi registered to that station (the same as revoke_device_token for each: it can no longer send anything);
--   * sets the station to inactive, so its pin leaves the map. Its past readings stay.
-- It does NOT touch the host's sign-up row: change that yourself in the Table Editor (status 'ended' or 'installed') if hosting is over.
-- retire_meter('meter-05', true) is a dry run: it shows what it would cut off and changes nothing.
-- It returns the Pi serial(s) it cut off, plus the two steps it cannot do for you (below).
--
-- The other step, by hand, the same day:
--   Raspberry Pi Connect (connect.raspberrypi.com > Devices): remove that Pi.
--   (The meter code is in the public mhnp-pi-open repo, so there is no GitHub key to delete. A Pi set up before Dec 7 2026
--   may still have an old deploy key on the archived private mhnp-pi repo: delete it there if so.)
-- To bring a recovered Pi back: select public.issue_device_token('SERIAL', 'meter-05'); then  update public.stations set is_active = true
-- where id = 'meter-05';  and set the token on the Pi as in device_auth.sql. (Re-adding it to Connect is by hand too.)

create or replace function public.retire_meter(p_station_id text, p_dry_run boolean default false)
returns text
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  v_serials text;
  v_n       integer;
begin
  if not exists (select 1 from public.stations where id = p_station_id) then
    raise exception 'no station called %', p_station_id;
  end if;

  select string_agg(hardware_serial, ', ' order by hardware_serial), count(*)
    into v_serials, v_n
    from public.devices where station_id = p_station_id;

  if not p_dry_run then
    update public.devices  set token_hash = null where station_id = p_station_id;
    update public.stations set is_active = false where id = p_station_id;
  end if;

  return case when p_dry_run then 'DRY RUN, nothing changed. Would cut off ' else 'Cut off ' end
         || v_n || ' Pi(s) at ' || p_station_id || coalesce(' (serial ' || v_serials || ')', '')
         || ' and hide the station from the map.'
         || E'\nNow, by hand: remove it from Raspberry Pi Connect.';
end
$fn$;

revoke all on function public.retire_meter(text, boolean) from public, anon, authenticated;
