-- ADD (OR UPDATE) A STATION IN ONE STEP: save_station()
--
-- Replaces the hand-run steps from stations_public.sql, stations_corridor.sql, stations_public_location.sql and
-- stations_host_wanted.sql with one call that does them all, in one transaction, and refuses to save if a privacy rule is broken:
--   * keeps the monitor's REAL position privately (exact_latitude / exact_longitude) and the exact address privately (address);
--   * sets the PUBLIC pin, and refuses if it is under 250 m (about 2-3 blocks) from the real position;
--   * requires the public stretch of street (segment) and a 311 report address (report_location) that is not the host's address;
--   * requires the sensor distance (feet from the mic to the center of the nearest travel lane);
--   * requires the monitor's zone district (find it with zoning_lookup.py) and applies the siting rule (revised Nov 1 2026):
--     monitors go at homes where people live: in a RESIDENTIAL zone, or in a MIXED-USE zone (mixed use MX, main street MS,
--     residential mixed use RX) with at least 500 residents within 1,000 ft (2020 Census; zoning_lookup.py counts them).
--     Never downtown (D-), commercial corridor (CC), industrial, campus, open space or a PUD. The zone district stays private;
--     whether the site is residential or mixed-use (zone_type) is public, so readers can compare monitors fairly;
--   * takes the street's average daily traffic and its source (find it with traffic_lookup.py), so the site can show loud passes
--     as a share of all passing vehicles. Optional, but it tells you when it's missing;
--   * optionally: links a Pi that already has a token, removes the District's "Host wanted" placeholder, and marks the
--     host's sign-up as installed with this station's id.
-- If any check fails, NOTHING is saved (no half-made station). Run it with p_dry_run => true first: it runs every check and shows
-- what it would do, and saves nothing.
--
-- It is for YOU, in the Supabase SQL editor only. The website's public key cannot call it.
-- Needs: stations_public.sql, stations_host_wanted.sql part 1, stations_corridor.sql (parts 1 and 3), stations_public_location.sql
-- part 1, host_agreements.sql, device_auth.sql, stations_traffic.sql. Paste the WHOLE file and run it once. Safe to run again. It changes no data by itself.
--
-- What it cannot check for you (look at the map afterwards):
--   * that the public pin is in the SAME council district as the monitor (the district is worked out on the site, from the pin);
--   * that report_location is a public building or business, not someone's home.

-- ===== the zone district column (PRIVATE: the website's public key is never granted it) ===============================
alter table public.stations add column if not exists zone_district text;
comment on column public.stations.zone_district is
  'Denver zone district at the monitor''s real address (e.g. U-SU-C), from zoning_lookup.py. Private. Must pass the siting rule (residential, or mixed-use with 500+ residents within 1,000 ft).';

-- ===== zone type (PUBLIC) and residents nearby (PRIVATE) =================================================================
alter table public.stations add column if not exists zone_type text;
comment on column public.stations.zone_type is
  'Public: ''residential'' or ''mixed-use'', from the zone district by save_station. Shown on the station panel.';
alter table public.stations add column if not exists residents_1000ft integer;
comment on column public.stations.residents_1000ft is
  'Private: 2020 Census residents within 1,000 ft of the monitor, from zoning_lookup.py. Mixed-use sites need 500 or more.';
-- stations is read through column grants (stations_public_location.sql); zone_type joins the public columns
grant select (zone_type) on public.stations to anon, authenticated;
-- stations saved before the rule had both: fill zone_type in for residential ones
update public.stations set zone_type = 'residential'
 where zone_type is null and zone_district is not null
   and (upper(zone_district) ~ '^[A-Z]-(SU|TU|RH|MU|RO)-[A-Z0-9.]+$' or upper(zone_district) ~ '^(R-[0-3X]|R-2-[AB]|RS-4)$');

-- ===== helper: is a Denver zone district residential? =====================================================================
-- Denver Zoning Code residential districts: single unit (SU), two unit (TU), row house (RH), multi unit (MU) and residential
-- office (RO), in any neighborhood context (S-, E-, U-, G-, C-), e.g. U-SU-C, E-TU-B, U-RH-2.5, G-MU-3, G-RO-3. Former Chapter 59
-- residential districts (R-0 to R-3, R-X, RS-4) still exist on some lots and count too. Mixed-use zones are handled by
-- _monitor_zone_type() below.
create or replace function public._is_residential_zone(p_zone text)
returns boolean
language sql immutable
set search_path = ''
as $$
  select coalesce(upper(btrim(p_zone)) ~ '^[A-Z]-(SU|TU|RH|MU|RO)-[A-Z0-9.]+$'
               or upper(btrim(p_zone)) ~ '^(R-[0-3X]|R-2-[AB]|RS-4)$', false);
$$;

-- ===== helper: residential, mixed-use or neither? =========================================================================
-- Mixed use: mixed use (MX), main street (MS) and residential mixed use (RX) districts in any context, e.g. C-MX-5, U-MS-3, C-RX-8.
-- All allow homes. Commercial corridor (CC), downtown (D-), industrial (I-), campus, open space and PUDs are none of these.
create or replace function public._monitor_zone_type(p_zone text)
returns text
language sql immutable
set search_path = ''
as $$
  select case when public._is_residential_zone(p_zone) then 'residential'
              when coalesce(upper(btrim(p_zone)) ~ '^[A-Z]-(MX|MS|RX)-[A-Z0-9.]+$', false) then 'mixed-use'
         end;
$$;

-- ===== helper: metres between two points (haversine) ======================================================================
create or replace function public._metres_between(lat1 double precision, lng1 double precision,
                                                  lat2 double precision, lng2 double precision)
returns double precision
language sql immutable
set search_path = ''
as $$
  select 6371000 * 2 * asin(sqrt(
           power(sin(radians(lat2 - lat1) / 2), 2)
         + cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2)));
$$;

-- ===== the function ========================================================================================================
-- An earlier version of this file with a different parameter list would sit beside the new one; drop any first.
do $drop$
declare f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname = 'save_station'
  loop
    execute 'drop function ' || f;
  end loop;
end
$drop$;

create function public.save_station(
  p_station_id          text,                          -- e.g. 'meter-03' (lowercase letters, numbers, dashes)
  p_name                text             default null, -- shown on the site, e.g. 'Colfax Ave (District 5)'
  p_address             text             default null, -- PRIVATE: the host's real address, e.g. '1234 E Colfax Ave, Denver, CO 80206'
  p_exact_latitude      double precision default null, -- PRIVATE: where the monitor really is
  p_exact_longitude     double precision default null,
  p_public_latitude     double precision default null, -- PUBLIC pin: a point 2-3 blocks away on the same street (e.g. an intersection)
  p_public_longitude    double precision default null,
  p_segment             text             default null, -- PUBLIC stretch, e.g. 'York St to Colorado Blvd'
  p_report_location     text             default null, -- 311 reports are filed here: a public building's address near the public pin
  p_sensor_distance_ft  real             default null, -- feet from the mic to the center of the nearest travel lane (5-500)
  p_corridor            text             default null, -- PUBLIC street label; left empty, it is made from the address ('E Colfax Ave')
  p_host_agreement_id   uuid             default null, -- the host's sign-up row (host_agreements.id), marked installed
  p_placeholder_id      text             default null, -- the "Host wanted" spot this replaces, e.g. 'host-d05'; it is deleted
  p_hardware_serial     text             default null, -- a Pi that ALREADY has a token; for a new Pi use issue_device_token afterwards
  p_installed_on        date             default null, -- defaults to today (Denver)
  p_signed_by           text             default null, -- your countersignature on the host agreement (your name)
  p_daily_traffic       integer          default null, -- PUBLIC: vehicles a day past the monitor, both directions (traffic_lookup.py)
  p_traffic_source      text             default null, -- PUBLIC: where that number is from, e.g. 'CDOT 2024'
  p_zone_district       text             default null, -- PRIVATE: zone district at the real address (zoning_lookup.py), e.g. 'U-SU-C'
  p_residents_1000ft    integer          default null, -- PRIVATE: residents within 1,000 ft (zoning_lookup.py); needed for mixed-use zones
  p_dry_run             boolean          default false
)
returns text
language plpgsql
volatile
set search_path = public, pg_temp
as $fn$
declare
  v_old        public.stations%rowtype;
  v_is_new     boolean;
  v_today      date := (now() at time zone 'America/Denver')::date;
  v_name       text;
  v_address    text;
  v_elat       double precision;
  v_elng       double precision;
  v_plat       double precision;
  v_plng       double precision;
  v_segment    text;
  v_report     text;
  v_dist       real;
  v_corridor   text;
  v_traffic    integer;
  v_tsource    text;
  v_zone       text;
  v_ztype      text;
  v_people     integer;
  v_metres     double precision;
  v_host       public.host_agreements%rowtype;
  v_ph         public.stations%rowtype;
  v_dev        public.devices%rowtype;
  v_notes      text[] := '{}';
  v_out        text;
begin
  -- ----- the station id -----------------------------------------------------------------------------------------------
  p_station_id := lower(btrim(coalesce(p_station_id, '')));
  if p_station_id !~ '^[a-z0-9][a-z0-9-]{1,38}[a-z0-9]$' then
    raise exception 'station id must be 3-40 lowercase letters, numbers or dashes, e.g. meter-03 (got "%")', p_station_id;
  end if;
  if p_station_id like 'host-%' then
    raise exception 'ids starting with host- are for "Host wanted" placeholders. Give the monitor its own id (e.g. meter-03) and pass the placeholder as p_placeholder_id';
  end if;

  select * into v_old from public.stations where id = p_station_id for update;
  v_is_new := not found;
  if not v_is_new and coalesce(v_old.status, 'active') = 'recruiting' then
    raise exception 'station % is a "Host wanted" placeholder; use a new id and pass this one as p_placeholder_id', p_station_id;
  end if;

  -- ----- the values: a new station needs all of them; an existing one keeps what you leave out ---------------------------------
  v_name     := nullif(btrim(coalesce(p_name,            case when v_is_new then null else v_old.name end)), '');
  v_address  := nullif(btrim(coalesce(p_address,         case when v_is_new then null else v_old.address end)), '');
  v_elat     := coalesce(p_exact_latitude,   case when v_is_new then null else v_old.exact_latitude end);
  v_elng     := coalesce(p_exact_longitude,  case when v_is_new then null else v_old.exact_longitude end);
  v_plat     := coalesce(p_public_latitude,  case when v_is_new then null else v_old.latitude end);
  v_plng     := coalesce(p_public_longitude, case when v_is_new then null else v_old.longitude end);
  v_segment  := nullif(btrim(coalesce(p_segment,         case when v_is_new then null else v_old.segment end)), '');
  v_report   := nullif(btrim(coalesce(p_report_location, case when v_is_new then null else v_old.report_location end)), '');
  v_dist     := coalesce(p_sensor_distance_ft, case when v_is_new then null else v_old.sensor_distance_ft end);
  v_corridor := nullif(btrim(coalesce(p_corridor,        case when v_is_new then null else v_old.corridor end)), '');
  v_traffic  := coalesce(p_daily_traffic, case when v_is_new then null else v_old.daily_traffic end);
  v_tsource  := nullif(btrim(coalesce(p_traffic_source,  case when v_is_new then null else v_old.traffic_source end)), '');
  v_zone     := upper(nullif(btrim(coalesce(p_zone_district, case when v_is_new then null else v_old.zone_district end)), ''));
  v_people   := coalesce(p_residents_1000ft, case when v_is_new then null else v_old.residents_1000ft end);

  if v_name is null            then raise exception 'p_name is required (shown on the site)'; end if;
  if v_address is null         then raise exception 'p_address is required (the real address; it stays private)'; end if;
  if v_elat is null or v_elng is null then
    raise exception 'p_exact_latitude and p_exact_longitude are required (where the monitor really is; they stay private)';
  end if;
  if v_plat is null or v_plng is null then
    raise exception 'p_public_latitude and p_public_longitude are required (the public pin, 2-3 blocks away on the same street)';
  end if;
  if v_segment is null         then raise exception 'p_segment is required, e.g. ''W 32nd Ave to W 38th Ave'''; end if;
  if v_report is null          then raise exception 'p_report_location is required (a public building''s street address; Denver 311 does not accept intersections)'; end if;
  if v_dist is null            then raise exception 'p_sensor_distance_ft is required (feet from the mic to the center of the nearest travel lane)'; end if;
  if v_zone is null            then raise exception 'p_zone_district is required. Look it up: python zoning_lookup.py "<the host''s address>"'; end if;

  -- ----- siting: homes where people live (residential, or mixed-use with 500+ residents within 1,000 ft) ----------------------
  v_ztype := public._monitor_zone_type(v_zone);
  if v_ztype is null then
    raise exception 'the monitor''s address is zoned %, which the siting rule doesn''t allow. Monitors go at homes in a residential zone, or in a mixed-use zone (MX, MS, RX) with 500+ residents nearby; never downtown (D-), commercial corridor (CC), industrial, campus, open space or a PUD. Nothing was saved', v_zone;
  end if;
  if v_ztype = 'mixed-use' then
    if v_people is null then
      raise exception '% is a mixed-use zone, so the site needs at least 500 residents within 1,000 ft. Count them with: python zoning_lookup.py "<the host''s address>", then pass p_residents_1000ft. Nothing was saved', v_zone;
    end if;
    if v_people < 500 then
      raise exception '% is a mixed-use zone with % residents within 1,000 ft; the siting rule needs at least 500. Nothing was saved', v_zone, v_people;
    end if;
  end if;
  if v_people is not null and (v_people < 0 or v_people > 100000) then
    raise exception 'p_residents_1000ft must be 0 to 100,000 (got %)', v_people;
  end if;
  if v_zone ~ '^R' then
    v_notes := v_notes || format('NOTE: %s is a former Chapter 59 residential district; check it on Denver''s zoning map.', v_zone);
  end if;

  -- ----- sanity and privacy checks ---------------------------------------------------------------------------------------------
  if char_length(v_name) > 80 then raise exception 'p_name is longer than 80 characters'; end if;
  if char_length(v_segment) > 80 then raise exception 'p_segment is longer than 80 characters'; end if;
  if v_dist < 5 or v_dist > 500 then raise exception 'p_sensor_distance_ft must be 5 to 500 feet (got %)', v_dist; end if;

  -- Denver, roughly (includes the airport). Catches swapped or sign-flipped coordinates.
  if not (v_elat between 39.60 and 39.92 and v_elng between -105.12 and -104.59) then
    raise exception 'the exact position (%, %) is not in Denver. Latitude comes first, and longitude is negative (about -105.0)', v_elat, v_elng;
  end if;
  if not (v_plat between 39.60 and 39.92 and v_plng between -105.12 and -104.59) then
    raise exception 'the public pin (%, %) is not in Denver. Latitude comes first, and longitude is negative (about -105.0)', v_plat, v_plng;
  end if;

  v_metres := public._metres_between(v_elat, v_elng, v_plat, v_plng);
  if v_metres < 250 then
    raise exception 'the public pin is only % m from the monitor; it must be at least 250 m (about 2-3 blocks) away. Nothing was saved', round(v_metres::numeric);
  end if;
  if v_metres > 1000 then
    v_notes := v_notes || format('NOTE: the public pin is %s m from the monitor (over 1 km). Check it is still on the right stretch of street.', round(v_metres::numeric));
  end if;

  if lower(regexp_replace(v_report, '\W', '', 'g')) = lower(regexp_replace(v_address, '\W', '', 'g'))
     or lower(split_part(v_report, ',', 1)) = lower(split_part(v_address, ',', 1)) then
    raise exception 'p_report_location is the host''s own address. Use a public building or business near the public pin';
  end if;
  if v_report !~ '^\d' then
    raise exception 'p_report_location must be a street address starting with a house number (Denver 311 does not accept intersections), e.g. ''3550 Federal Blvd, Denver, CO 80211''';
  end if;
  if v_segment ~ '^\d' then
    raise exception 'p_segment looks like an address (it starts with a number). Use a stretch of street, e.g. ''W 32nd Ave to W 38th Ave''';
  end if;
  if v_corridor ~ '^\d' then
    raise exception 'p_corridor looks like an address (it starts with a number). Use the street only, e.g. ''Federal Blvd''';
  end if;
  if position(lower(split_part(v_address, ',', 1)) in lower(v_name || ' ' || v_segment || ' ' || coalesce(v_corridor, ''))) > 0 then
    raise exception 'the host''s street address appears in the public name, segment or corridor. Use the street name only';
  end if;
  if v_traffic is null then
    v_notes := v_notes || 'NOTE: no daily traffic count, so the site won''t show loud passes as a share of traffic for this monitor. Look it up with traffic_lookup.py and add p_daily_traffic and p_traffic_source.'::text;
  else
    if v_traffic < 500 or v_traffic > 300000 then
      raise exception 'p_daily_traffic must be 500 to 300,000 vehicles a day (got %)', v_traffic;
    end if;
    if v_tsource is null then
      raise exception 'p_traffic_source is required with p_daily_traffic, e.g. ''CDOT 2024'' (it is shown on the site next to the number)';
    end if;
    if char_length(v_tsource) > 60 then raise exception 'p_traffic_source is longer than 60 characters'; end if;
    if v_traffic % 1000 <> 0 then
      v_notes := v_notes || format('NOTE: daily traffic is %s; the site rounds it to the nearest 1,000 when it shows it.', v_traffic);
    end if;
  end if;
  if v_dist < 50 then
    v_notes := v_notes || format('NOTE: the sensor is %s ft from the lane center; the aim is at least 50 ft.', v_dist);
  end if;

  -- ----- the host's sign-up --------------------------------------------------------------------------------------------------
  if p_host_agreement_id is not null then
    select * into v_host from public.host_agreements where id = p_host_agreement_id for update;
    if not found then
      raise exception 'no host sign-up with id %', p_host_agreement_id;
    end if;
    if v_host.status in ('ended', 'declined') then
      raise exception 'that host sign-up is marked %; change its status first if this is right', v_host.status;
    end if;
    if v_host.station_id is not null and v_host.station_id <> p_station_id then
      raise exception 'that host sign-up is already linked to station %', v_host.station_id;
    end if;
    if exists (select 1 from public.host_agreements
                where station_id = p_station_id and id <> p_host_agreement_id and status = 'installed') then
      raise exception 'another host sign-up is already installed at station %; mark it ended first', p_station_id;
    end if;
    if lower(regexp_replace(v_host.address, '\W', '', 'g')) <> lower(regexp_replace(v_address, '\W', '', 'g')) then
      v_notes := v_notes || 'NOTE: p_address differs from the address on the host''s sign-up. Check you picked the right sign-up.'::text;
    end if;
  end if;

  -- ----- the placeholder it replaces -------------------------------------------------------------------------------------------
  if p_placeholder_id is not null then
    select * into v_ph from public.stations where id = lower(btrim(p_placeholder_id)) for update;
    if not found then
      raise exception 'no placeholder station called %', p_placeholder_id;
    end if;
    if coalesce(v_ph.status, 'active') <> 'recruiting' then
      raise exception 'station % is a real monitor, not a "Host wanted" placeholder; it was not removed', v_ph.id;
    end if;
    if exists (select 1 from public.noise_logs where station_id = v_ph.id limit 1)
       or exists (select 1 from public.pending_reports where station_id = v_ph.id limit 1)
       or exists (select 1 from public.devices where station_id = v_ph.id) then
      raise exception 'placeholder % has readings, reports or a Pi linked to it; it was not removed. Check what is pointing at it', v_ph.id;
    end if;
  end if;

  -- ----- the Pi ----------------------------------------------------------------------------------------------------------------
  if p_hardware_serial is not null then
    select * into v_dev from public.devices where hardware_serial = btrim(p_hardware_serial) for update;
    if not found then
      raise exception 'no Pi with serial % yet. Leave p_hardware_serial out, save the station, then run: select public.issue_device_token(''%'', ''%'');',
        btrim(p_hardware_serial), btrim(p_hardware_serial), p_station_id;
    end if;
    if v_dev.station_id is not null and v_dev.station_id <> p_station_id then
      v_notes := v_notes || format('NOTE: Pi %s moves from station %s to %s. Its old readings stay with %s.',
                                   v_dev.hardware_serial, v_dev.station_id, p_station_id, v_dev.station_id);
    end if;
    if v_dev.token_hash is null then
      v_notes := v_notes || format('NOTE: Pi %s has no token (revoked or never issued). Run: select public.issue_device_token(''%s'', ''%s'');',
                                   v_dev.hardware_serial, v_dev.hardware_serial, p_station_id);
    end if;
  end if;

  -- ----- the summary ------------------------------------------------------------------------------------------------------------
  v_out := format(
    E'%s station %s\n'
    '  public:   %s | %s | %s | pin %s, %s (%s m from the monitor)\n'
    '  private:  %s | monitor at %s, %s | 311 reports filed at %s\n'
    '  sensor:   %s ft from the lane center\n'
    '  zoning:   %s (%s%s)\n'
    '  traffic:  %s',
    case when p_dry_run then 'DRY RUN (nothing saved):' when v_is_new then 'ADDED' else 'UPDATED' end,
    p_station_id,
    v_name, coalesce(v_corridor, '(made from the address)'), v_segment, round(v_plat::numeric, 5), round(v_plng::numeric, 5),
    round(v_metres::numeric),
    v_address, round(v_elat::numeric, 6), round(v_elng::numeric, 6), v_report,
    v_dist,
    v_zone, v_ztype, case when v_people is null then '' else format(', %s residents within 1,000 ft', v_people) end,
    case when v_traffic is null then '(not set)' else format('%s vehicles a day (%s)', v_traffic, v_tsource) end);
  if p_host_agreement_id is not null then
    v_out := v_out || format(E'\n  host:     sign-up of %s marked installed (on %s)', v_host.name, coalesce(p_installed_on, v_host.installed_on, v_today));
  end if;
  if p_placeholder_id is not null then
    v_out := v_out || format(E'\n  removed:  placeholder %s (%s)', v_ph.id, v_ph.name);
  end if;
  if p_hardware_serial is not null then
    v_out := v_out || format(E'\n  Pi:       %s linked', v_dev.hardware_serial);
  end if;
  if array_length(v_notes, 1) > 0 then
    v_out := v_out || E'\n' || array_to_string(v_notes, E'\n');
  end if;

  if p_dry_run then
    return v_out;
  end if;

  -- ----- write it all (one transaction: an error anywhere above or below saves nothing) ----------------------------------------
  if v_is_new then
    insert into public.stations (id, name, address, latitude, longitude, exact_latitude, exact_longitude,
                                 segment, report_location, sensor_distance_ft, corridor, daily_traffic, traffic_source,
                                 zone_district, zone_type, residents_1000ft, is_active, status)
    values (p_station_id, v_name, v_address, v_plat, v_plng, v_elat, v_elng,
            v_segment, v_report, v_dist, v_corridor, v_traffic, v_tsource, v_zone, v_ztype, v_people, true, 'active');
  else
    update public.stations
       set name = v_name, address = v_address, latitude = v_plat, longitude = v_plng,
           exact_latitude = v_elat, exact_longitude = v_elng, segment = v_segment, report_location = v_report,
           sensor_distance_ft = v_dist, corridor = v_corridor, daily_traffic = v_traffic, traffic_source = v_tsource,
           zone_district = v_zone, zone_type = v_ztype, residents_1000ft = v_people, is_active = true, status = 'active'
     where id = p_station_id;
  end if;

  if p_placeholder_id is not null then
    delete from public.stations where id = v_ph.id;
  end if;

  if p_hardware_serial is not null then
    update public.devices set station_id = p_station_id where hardware_serial = v_dev.hardware_serial;
  end if;

  if p_host_agreement_id is not null then
    update public.host_agreements
       set status            = 'installed',
           station_id        = p_station_id,
           installed_on      = coalesce(p_installed_on, installed_on, v_today),
           project_signed_by = coalesce(nullif(btrim(p_signed_by), ''), project_signed_by),
           project_signed_on = case when nullif(btrim(p_signed_by), '') is not null
                                    then coalesce(project_signed_on, v_today) else project_signed_on end
     where id = p_host_agreement_id;
  end if;

  notify pgrst, 'reload schema';
  return v_out;
end
$fn$;

-- SQL editor only: the website's public key (anon) and logged-in users cannot call it.
revoke all on function public.save_station(text, text, text, double precision, double precision, double precision, double precision,
                                           text, text, real, text, uuid, text, text, date, text, integer, text, text, integer, boolean)
  from public, anon, authenticated;
revoke all on function public._is_residential_zone(text) from public, anon, authenticated;
revoke all on function public._monitor_zone_type(text) from public, anon, authenticated;
revoke all on function public._metres_between(double precision, double precision, double precision, double precision)
  from public, anon, authenticated;


-- ===== HOW TO USE IT: run these one at a time, WITHOUT the leading "--" ==================================================
--
-- Step 1: find the host's sign-up id:
--   select id, name, address, shaded, status from public.host_agreements where status <> 'declined' order by created_at desc;
--
-- Step 2: dry run. Fill in your values; nothing is saved. Fix anything it complains about and run it again.
--   (Positions: in Google Maps, right-click the spot and click the coordinates at the top of the menu to copy them.)
--   select public.save_station(
--     p_station_id         => 'meter-03',
--     p_name               => 'Colfax Ave',
--     p_address            => '1234 E Colfax Ave, Denver, CO 80206',
--     p_exact_latitude     => 39.7401,  p_exact_longitude  => -104.9700,
--     p_public_latitude    => 39.7401,  p_public_longitude => -104.9600,
--     p_segment            => 'Downing St to York St',
--     p_report_location    => '1600 E Colfax Ave, Denver, CO 80218',
--     p_sensor_distance_ft => 55,
--     p_host_agreement_id  => '<id from step 1>',
--     p_placeholder_id     => 'host-d10',
--     p_signed_by          => 'Your Name',
--     p_daily_traffic      => 31000,          -- from: python traffic_lookup.py <exact lat> <exact lng>
--     p_traffic_source     => 'CDOT 2024',
--     p_zone_district      => 'U-SU-C',       -- from: python zoning_lookup.py "1234 E Colfax Ave"
--     p_residents_1000ft   => 850,            -- same script; required for a mixed-use zone (500 or more)
--     p_dry_run            => true);
--
-- Step 3: the same call with p_dry_run => false (or leave that line out) saves it.
--
-- Step 4 (a NEW Pi): give it a token linked to the station, and copy the token it shows into the Pi's .env as DEVICE_TOKEN:
--   select public.issue_device_token('<serial from setup.sh>', 'meter-03');
--   (For a Pi that already has a token, pass p_hardware_serial => '<serial>' in step 2 instead.)
--
-- Step 5: open the live map and check the pin is in the right council district and on the right street, then run the
-- privacy check (PART 3 of stations_public_location.sql); every active monitor should say OK.
--
-- To change something later (move the public pin, fix the distance): call it with the station id and just the values that change.
--   select public.save_station('meter-01', p_sensor_distance_ft => 50);
--   select public.save_station('meter-01', p_daily_traffic => 35000, p_traffic_source => 'CDOT 2024');
--
-- Stations saved before the zoning check have no zone yet, so their next save asks for it. meter-01 is U-SU-C (single unit):
--   select public.save_station('meter-01', p_zone_district => 'U-SU-C', p_dry_run => true);
-- If that says the public pin is too close to the monitor, move the pin on the same stretch before saving, e.g.
--   select public.save_station('meter-01', p_zone_district => 'U-SU-C', p_public_latitude => <lat>, p_public_longitude => <lng>);
