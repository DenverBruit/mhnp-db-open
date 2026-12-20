-- Pulse numbers for each pass: how fast, how deep and how regular the low-frequency beating of a loud vehicle is.
--
-- WHY: dBA and dBC give a pass's loudness, not its character. The deep, grating "thump" of some loud vehicles is a repeating
-- rise and fall of the low bands several times a second, and neither number sees it. With OCT_PULSE=1 an Oct meter reads the
-- 63-160 Hz bands about 40 times a second while a pass is loud, and sums up the rise and fall of that level in a few numbers.
-- Research only: nothing on the site, in the public CSV, in an event rule or in a 311 report uses them.
--
-- WHAT IT ADDS (nothing existing changes):
--   noise_passes   pulse_hz      the pulse rate: the strongest rate of rise and fall of the 63-160 Hz level, between 2 and 16 a second
--                  pulse_db      how deep it is: the peak-to-peak swing, in dB, of a steady beat at that rate
--                  pulse_share   how regular it is, 0 to 1: the share of all 2-16 a second beating that sits within 0.5 a second
--                                of the strongest rate. Plain random variation scores about 0.1; a steady thump scores much higher
--                  pulse_s       seconds of the pass's loudest part that were analysed (at least 2, else all five are null)
--                  pulse_spec    the beating at every rate, so the numbers above can be worked out again a different way later:
--                                57 numbers, the peak-to-peak swing in dB at 2.00, 2.25 ... 16.00 a second (jsonb array)
--                  All null for a legacy sensor, a Pi with OCT_PULSE off, a Pi on older code, and a pass too short to measure.
--   _clean_pulse_spec()   the check: an array of exactly 57 numbers from 0 to 100, else stored as null.
--   device_push_passes()  re-created to store them. Otherwise identical to the version in oct_band_series.sql (same columns, same
--                  series handling, same grants). A bad pulse number is stored as null, never a reason to refuse the row.
--
-- (Dec 20 2026: the Pi now reads the 40 to 200 Hz bands instead (40, 50, 63, 80, 100, 125, 160, 200), because the strongest tones of loud
--  passes sit mostly at 40-63 Hz and in some at 125 Hz; passes from before then are 63-160 Hz, and nothing in the table tells them apart
--  except the date.)
-- The level that is analysed is the power sum of the five third-octave bands 63, 80, 100, 125 and 160 Hz, unweighted, read with the
-- sensor's averaging time set to OCT_PULSE_TAVG_MS (31 ms by default, not the usual 125 ms). Compare pulse numbers only between
-- passes measured with the same setting.
--
-- Size: five small numbers and 57 more per recorded pass, about 0.4 KB (roughly 10 to 15 MB a month for one busy meter).
-- The columns of noise_passes are already readable through the API; they are left out of the public CSV and the site.
--
-- WHAT TO RUN, AND IN WHAT ORDER: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again. Run it
-- AFTER oct_band_series.sql (it replaces that file's pass upload function). If passes.sql, dbz.sql, oct_bands.sql or
-- oct_band_series.sql is run again later, run this one again after it (whats_installed.sql flags it).
-- When several parts change: database (this file) first, then the meter (bash update.sh, then OCT_PULSE=1 in .env on the Oct
-- meter, restart), then the website (nothing changes). A meter on the new code before this file is run keeps working, but the
-- pulse numbers it uploads in the meantime are dropped.

-- ===== Columns ===============================================================================================================
alter table public.noise_passes add column if not exists pulse_hz    real;
alter table public.noise_passes add column if not exists pulse_db    real;
alter table public.noise_passes add column if not exists pulse_share real;
alter table public.noise_passes add column if not exists pulse_s     real;
alter table public.noise_passes add column if not exists pulse_spec  jsonb;
comment on column public.noise_passes.pulse_hz    is 'Oct research (OCT_PULSE): strongest rate, 2 to 16 a second, of the beating of the low-frequency level (40-200 Hz from Dec 20 2026, 63-160 Hz before) during the loudest part of the pass. Null if not measured.';
comment on column public.noise_passes.pulse_db    is 'Oct research: peak-to-peak swing in dB of a steady beat at pulse_hz that matches the measured beating at that rate.';
comment on column public.noise_passes.pulse_share is 'Oct research: 0 to 1, share of the 2-16 a second beating within 0.5 a second of pulse_hz (random variation scores about 0.1).';
comment on column public.noise_passes.pulse_s     is 'Oct research: seconds of the pass that were analysed for the pulse numbers.';
comment on column public.noise_passes.pulse_spec  is 'Oct research: 57 numbers, peak-to-peak swing in dB at 2.00, 2.25 ... 16.00 beats a second (the whole beating spectrum behind pulse_hz / pulse_db / pulse_share).';

-- ===== Check =================================================================================================================
-- A beating spectrum is kept only if it is an array of exactly 57 numbers, each from 0 to 100.
create or replace function public._clean_pulse_spec(p_spec jsonb)
returns jsonb
language sql immutable
set search_path = public, pg_temp
as $fn$
  select case
    when p_spec is not null and jsonb_typeof(p_spec) = 'array' and jsonb_array_length(p_spec) = 57
         and not exists (select 1 from jsonb_array_elements(p_spec) e
                         where not (case when jsonb_typeof(e) = 'number' then (e #>> '{}')::numeric between 0 and 100
                                         else false end))
    then p_spec
  end
$fn$;
-- Used only inside device_push_passes (which runs as its owner), so nobody is granted it.
revoke all on function public._clean_pulse_spec(jsonb) from public, anon, authenticated;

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
                                        pulse_hz, pulse_db, pulse_share, pulse_s, pulse_spec)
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
         public._clean_pulse_spec(x.pulse_spec)
  from jsonb_to_recordset(p_rows) as x(start_at timestamptz, peak_at timestamptz, max_dba real, dbc_at_max_dba real,
                                        max_dbc real, dba_at_max_dbc real,
                                        duration_s real, seconds smallint, lae real, lce real,
                                        base_dba real, base_dbc real, is_event boolean, ended text,
                                        max_dbz real, lze real, bands_at_max_dba jsonb, bands_at_max_dbc jsonb,
                                        pulse_hz real, pulse_db real, pulse_share real, pulse_s real, pulse_spec jsonb)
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
