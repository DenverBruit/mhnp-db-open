-- Oct third-octave bands in the research data: passes.
--
-- WHY: the Oct sensor (PCB Artists, VERSION 0xAD) also measures 27 third-octave bands from 20 Hz to 8 kHz. Recording them for
-- each loud pass shows WHERE in the spectrum a loud vehicle's sound sits (the deep rumble and the roar), which dBA, dBC and dBZ
-- can only summarize. Research only: nothing on the site, in the public CSV, in an event rule or in a 311 report uses them.
--
-- WHAT IT ADDS (nothing existing changes):
--   noise_passes   bands_at_max_dba, bands_at_max_dbc   27 levels each (jsonb array, lowest band first), the third-octave
--                  levels measured at the very reading where the pass peaked in dBA, and at the very one where it peaked in
--                  dBC (the same two readings that give dbc_at_max_dba and dba_at_max_dbc). Null for a legacy sensor, a Pi
--                  with OCT_BANDS off, a Pi on older code, and any pass whose peak reading had no complete set of bands.
--   device_push_passes()   re-created to store them. A bad set (not an array of exactly 27 numbers, each from 0 to 160) is
--                  stored as null, never a reason to refuse the row. Otherwise identical to the version in dbz.sql.
--
-- Bands are UNWEIGHTED dB SPL, averaged over 125 ms (the Pi sets the sensor's TAVG). The dBA/dBC calibration offsets are NOT
-- applied to them. Band edges: the 27 third-octave centre frequencies from 20 Hz to 8 kHz (20, 25, 31.5, 40, 50, 63, 80, 100,
-- 125, 160, 200, 250, 315, 400, 500, 630, 800, 1k, 1.25k, 1.6k, 2k, 2.5k, 3.15k, 4k, 5k, 6.3k, 8k Hz), the order of the
-- sensor's registers 0x64 to 0x99. Check them against a reference before quoting any band figure.
--
-- Size: about 27 numbers x 2 per recorded pass, only on Oct meters with OCT_BANDS=1 (roughly 10 MB a month or less per meter).
-- Both tables already grant SELECT on the whole table to anon/authenticated, so, like max_dbz, the new columns can be read
-- through the API; they are left out of the public CSV and the site.
--
-- WHAT TO RUN, AND IN WHAT ORDER: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again.
-- Run it AFTER passes.sql and dbz.sql (it replaces their pass upload function). If either of those files is run again later,
-- run this one again after it (whats_installed.sql flags it), and then oct_band_series.sql again if it has been run.
-- When several parts change: database (this file) first, then meters (bash update.sh, then OCT_BANDS=1 in .env on an Oct
-- meter), then the website (nothing changes). A meter on the new code before this file is run keeps working, but the bands it
-- uploads in the meantime are dropped.

-- ===== Columns ===============================================================================================================
alter table public.noise_passes add column if not exists bands_at_max_dba jsonb;
alter table public.noise_passes add column if not exists bands_at_max_dbc jsonb;
comment on column public.noise_passes.bands_at_max_dba is 'Oct sensor: the 27 third-octave levels (20 Hz to 8 kHz, unweighted dB SPL, 125 ms average, lowest band first) at the reading where the pass peaked in dBA. Null without an Oct or before oct_bands.sql.';
comment on column public.noise_passes.bands_at_max_dbc is 'Oct sensor: the same 27 levels at the reading where the pass peaked in dBC.';

-- ===== Check ===============================================================================================================
-- A set of bands is kept only if it is an array of exactly 27 numbers, each from 0 to 160 dB.
create or replace function public._clean_bands(p_bands jsonb)
returns jsonb
language sql immutable
set search_path = public, pg_temp
as $fn$
  select case
    when p_bands is not null and jsonb_typeof(p_bands) = 'array' and jsonb_array_length(p_bands) = 27
         and not exists (select 1 from jsonb_array_elements(p_bands) e
                         where not (case when jsonb_typeof(e) = 'number' then (e #>> '{}')::numeric between 0 and 160
                                         else false end))
    then p_bands
  end
$fn$;
-- Used only inside device_push_passes (which runs as its owner), so nobody is granted it.
revoke all on function public._clean_bands(jsonb) from public, anon, authenticated;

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
                                        max_dbz, lze, bands_at_max_dba, bands_at_max_dbc)
  select d.station_id, x.start_at, x.peak_at, x.max_dba, x.dbc_at_max_dba, x.max_dbc, x.dba_at_max_dbc,
         x.duration_s, x.seconds, x.lae, x.lce, x.base_dba, x.base_dbc, coalesce(x.is_event, false), left(x.ended, 20),
         case when x.max_dbz between 0 and 160 then x.max_dbz end,   -- a bad dBZ is stored as null
         case when x.lze between 0 and 200 then x.lze end,
         public._clean_bands(x.bands_at_max_dba),                    -- a bad set of bands is stored as null
         public._clean_bands(x.bands_at_max_dbc)
  from jsonb_to_recordset(p_rows) as x(start_at timestamptz, peak_at timestamptz, max_dba real, dbc_at_max_dba real,
                                        max_dbc real, dba_at_max_dbc real,
                                        duration_s real, seconds smallint, lae real, lce real,
                                        base_dba real, base_dbc real, is_event boolean, ended text,
                                        max_dbz real, lze real, bands_at_max_dba jsonb, bands_at_max_dbc jsonb)
  where x.start_at is not null and x.start_at <= now() + interval '10 minutes'
    and x.max_dba between 0 and 160 and x.max_dbc between 0 and 160
    and coalesce(x.duration_s, 0) between 0 and 600
    and coalesce(x.dbc_at_max_dba, 0) between 0 and 160 and coalesce(x.dba_at_max_dbc, 0) between 0 and 160
    and coalesce(x.base_dba, 0) between 0 and 160 and coalesce(x.base_dbc, 0) between 0 and 160
  on conflict (station_id, start_at) do nothing;
  get diagnostics n = row_count;
  return n;
end
$fn$;
revoke all on function public.device_push_passes(text, jsonb) from public;
grant execute on function public.device_push_passes(text, jsonb) to anon, authenticated, service_role;
