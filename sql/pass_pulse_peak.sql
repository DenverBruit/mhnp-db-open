-- The raw readings of each pass's loudest 4 seconds (pulse_peak), so a vehicle inside a blended pass can be measured on its own.
--
-- WHY: pass_pulse.sql stores numbers worked out over the whole loud part of a pass. When another vehicle follows within a few seconds,
-- the two are one pass and the pulsing of one vehicle is averaged with the other's quiet. A vehicle is loud for only 2 to 4 seconds as
-- it goes by, so the raw low-frequency level (63-160 Hz; 40-200 Hz from Dec 20 2026, named in band_hz) of the loudest 4 seconds is kept, and any measure (a different window, a different
-- rate range, a spectrogram) can be worked out from it later without recording again. Research only: nothing on the site, in the
-- public CSV, in an event rule or in a 311 report uses it. These are levels of three bands, not sound: no audio is stored.
--
-- WHAT IT ADDS (nothing existing changes):
--   noise_passes   pulse_peak   jsonb object {"from_s": seconds from the pass's first pulse reading to the window's start,
--                               "ms": [time of each reading, in ms from the window's start], "db": [its level, 0.1 dB, the power
--                               sum of the 63, 80, 100, 125 and 160 Hz bands, unweighted, 31 ms average]}. About 150 readings,
--                               roughly 1.3 KB. Null when the meter did not measure pulses, on older code, or for a pass with
--                               fewer than 20 readings.
--   _clean_pulse_peak()   the check: an object with arrays ms and db of the same length, 20 to 400 readings, ms whole numbers from 0 to
--                               10000 in time order, db from 0 to 160, and from_s from 0 to 600. A bad one is stored as null.
--   device_push_passes()  re-created: identical to the version in pass_pulse.sql plus pulse_peak. Same columns, same series handling, same grants.
--
-- Size: about 1.3 KB per recorded pass on a meter with OCT_PULSE=1 (under 1 MB a night at the night floor).
--
-- WHAT TO RUN, AND IN WHAT ORDER: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again. Run it
-- AFTER pass_pulse.sql (it replaces that file's pass upload function). If passes.sql, dbz.sql, oct_bands.sql, oct_band_series.sql or
-- pass_pulse.sql is run again later, run this one again after it (whats_installed.sql flags it).
-- When several parts change: database (this file) first, then the meter (bash update.sh, restart), then the website (nothing changes).
-- A meter on the new code before this file is run keeps working, but the pulse_peak it uploads in the meantime is dropped.

-- ===== Column ================================================================================================================
alter table public.noise_passes add column if not exists pulse_peak jsonb;
comment on column public.noise_passes.pulse_peak is 'Oct research (OCT_PULSE): raw readings of the pass''s loudest 4 seconds: {"from_s", "ms": [ms from window start], "db": [low-frequency level, dB, 31 ms average], "band_hz": [lowest, highest band] (absent = 63-160 Hz, before Dec 20 2026)}. Null if not measured.';

-- ===== Check =================================================================================================================
create or replace function public._clean_pulse_peak(p jsonb)
returns jsonb
language sql immutable
set search_path = public, pg_temp
as $fn$
  select case
    when p is not null and jsonb_typeof(p) = 'object'
         and jsonb_typeof(p -> 'ms') = 'array' and jsonb_typeof(p -> 'db') = 'array'
         and jsonb_array_length(p -> 'ms') between 20 and 400
         and jsonb_array_length(p -> 'ms') = jsonb_array_length(p -> 'db')
         and jsonb_typeof(p -> 'from_s') = 'number' and (p ->> 'from_s')::numeric between 0 and 600
         and not exists (select 1 from jsonb_array_elements(p -> 'ms') e
                         where not (case when jsonb_typeof(e) = 'number' then (e #>> '{}')::numeric between 0 and 10000
                                              and (e #>> '{}')::numeric = trunc((e #>> '{}')::numeric) else false end))
         and not exists (select 1 from jsonb_array_elements(p -> 'db') e
                         where not (case when jsonb_typeof(e) = 'number' then (e #>> '{}')::numeric between 0 and 160 else false end))
         and not exists (select 1 from jsonb_array_elements(p -> 'ms') with ordinality a(v, i)
                         join jsonb_array_elements(p -> 'ms') with ordinality b(v, i) on b.i = a.i + 1
                         where (b.v #>> '{}')::numeric < (a.v #>> '{}')::numeric)
    then p
  end
$fn$;
-- Used only inside device_push_passes (which runs as its owner), so nobody is granted it.
revoke all on function public._clean_pulse_peak(jsonb) from public, anon, authenticated;

-- ===== Pass upload ===========================================================================================================
-- A Pi uploads up to 500 passes at a time. Bad rows are skipped, copies of stored passes are ignored. Returns rows stored.
create or replace function public.device_push_passes(p_token text, p_rows jsonb)
returns integer
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  d public.devices := public._device_from_token(p_token);
  n integer;
begin
  if d.station_id is null then
    raise exception 'device % has no station assigned', d.hardware_serial;
  end if;
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) > 500 then
    raise exception 'p_rows must be an array of at most 500 passes';
  end if;
  insert into public.noise_passes as p (station_id, start_at, peak_at, max_dba, dbc_at_max_dba, max_dbc, dba_at_max_dbc,
                                        duration_s, seconds, lae, lce, base_dba, base_dbc, is_event, ended,
                                        max_dbz, lze, bands_at_max_dba, bands_at_max_dbc,
                                        pulse_hz, pulse_db, pulse_share, pulse_s, pulse_spec, pulse_peak)
  select d.station_id, x.start_at, x.peak_at, x.max_dba, x.dbc_at_max_dba, x.max_dbc, x.dba_at_max_dbc,
         x.duration_s, x.seconds, x.lae, x.lce, x.base_dba, x.base_dbc, coalesce(x.is_event, false), left(x.ended, 20),
         case when x.max_dbz between 0 and 160 then x.max_dbz end,   -- a bad dBZ is stored as null
         case when x.lze between 0 and 200 then x.lze end,
         public._clean_bands(x.bands_at_max_dba),                    -- a bad set of bands is stored as null
         public._clean_bands(x.bands_at_max_dbc),
         case when x.pulse_hz between 0 and 100 then x.pulse_hz end,      -- bad pulse numbers are stored as null
         case when x.pulse_db between 0 and 100 then x.pulse_db end,
         case when x.pulse_share between 0 and 1 then x.pulse_share end,
         case when x.pulse_s between 0 and 600 then x.pulse_s end,
         public._clean_pulse_spec(x.pulse_spec),
         public._clean_pulse_peak(x.pulse_peak)
  from jsonb_to_recordset(p_rows) as x(start_at timestamptz, peak_at timestamptz, max_dba real, dbc_at_max_dba real,
                                        max_dbc real, dba_at_max_dbc real,
                                        duration_s real, seconds smallint, lae real, lce real,
                                        base_dba real, base_dbc real, is_event boolean, ended text,
                                        max_dbz real, lze real, bands_at_max_dba jsonb, bands_at_max_dbc jsonb,
                                        pulse_hz real, pulse_db real, pulse_share real, pulse_s real, pulse_spec jsonb, pulse_peak jsonb)
  where x.start_at is not null and x.start_at <= now() + interval '10 minutes'
    and x.max_dba between 0 and 160 and x.max_dbc between 0 and 160
    and coalesce(x.duration_s, 0) between 0 and 600
    and coalesce(x.dbc_at_max_dba, 0) between 0 and 160 and coalesce(x.dba_at_max_dbc, 0) between 0 and 160
    and coalesce(x.base_dba, 0) between 0 and 160 and coalesce(x.base_dbc, 0) between 0 and 160
  on conflict (station_id, start_at) do nothing;
  get diagnostics n = row_count;
  -- The band series of each pass, for passes that are stored (a pass the check refused has no row, so no series).
  insert into public.noise_pass_series (station_id, start_at, readings)
  select d.station_id, x.start_at, public._clean_series(x.bands_series)
  from jsonb_to_recordset(p_rows) as x(start_at timestamptz, bands_series jsonb)
  where x.start_at is not null and public._clean_series(x.bands_series) is not null
    and exists (select 1 from public.noise_passes q where q.station_id = d.station_id and q.start_at = x.start_at)
  on conflict (station_id, start_at) do nothing;
  return n;
end
$fn$;
revoke all on function public.device_push_passes(text, jsonb) from public;
grant execute on function public.device_push_passes(text, jsonb) to anon, authenticated, service_role;
