-- dBZ (unweighted) levels in the research data: minute summaries and passes.
--
-- WHY: dBA discounts bass heavily, and dBC still trims the very lowest notes (below about 30 Hz). dBZ applies no weighting at
-- all, so the gap between dBZ and dBA shows the full low-frequency energy a dBA-only rule leaves out. The sensor already
-- measures dBZ in the same reading as dBA and dBC; until now the Pi didn't keep it.
--
-- WHAT IT ADDS (nothing existing changes; no site count, CSV, event rule or 311 report uses dBZ):
--   noise_minute   nz (dBZ readings in the minute), lzeq, lzmax, lz10, lz50, lz90
--   noise_passes   max_dbz (highest quarter-second dBZ in the pass), lze (dBZ sound exposure, dB re 1 s)
--   device_push_minutes() / device_push_passes()   re-created to store those fields (a bad dBZ value is stored as null,
--                  never a reason to refuse the row). Same as the versions in research_data.sql and passes.sql otherwise.
--
-- Calibration: the Pi adds its dBC offset to dBZ (the reference meter can't measure dBZ; C and Z weighting agree across the
-- middle of the range, where a sensitivity error shows up). Rows from before this change, or from a Pi on older code, have
-- null dBZ.
--
-- WHAT TO RUN, AND IN WHAT ORDER: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again.
-- Run it AFTER research_data.sql and passes.sql (it replaces their upload functions). If either of those files is run again
-- later, run this one again after it (whats_installed.sql flags it).
-- When several parts change: database (this file) first, then meters (bash update.sh), then the website (nothing changes).
-- A meter on the new code before this file is run keeps working, but the dBZ numbers it uploads in the meantime are dropped.

-- ===== Columns ===============================================================================================================
alter table public.noise_minute add column if not exists nz    smallint;
alter table public.noise_minute add column if not exists lzeq  real;
alter table public.noise_minute add column if not exists lzmax real;
alter table public.noise_minute add column if not exists lz10  real;
alter table public.noise_minute add column if not exists lz50  real;
alter table public.noise_minute add column if not exists lz90  real;
comment on column public.noise_minute.nz    is 'dBZ (unweighted) readings in the minute (normally the same as n; null before dbz.sql).';
comment on column public.noise_minute.lzeq  is 'Energy average of the dBZ readings (unweighted LZeq).';
comment on column public.noise_minute.lzmax is 'Loudest quarter-second dBZ.';
comment on column public.noise_minute.lz10  is 'dBZ exceeded 10 % of the minute.';
comment on column public.noise_minute.lz50  is 'dBZ exceeded 50 % of the minute.';
comment on column public.noise_minute.lz90  is 'dBZ exceeded 90 % of the minute (background).';

alter table public.noise_passes add column if not exists max_dbz real;
alter table public.noise_passes add column if not exists lze     real;
comment on column public.noise_passes.max_dbz is 'Highest quarter-second dBZ (unweighted) during the pass''s loud seconds. Null before dbz.sql.';
comment on column public.noise_passes.lze     is 'Sound exposure level of the pass, dBZ re 1 s. Null if any second of the pass had no dBZ reading.';
-- Both tables already grant SELECT on the whole table to anon/authenticated, which covers new columns.

-- ===== Minute upload =========================================================================================================
-- A Pi uploads up to 200 minutes at a time. Bad rows are skipped, copies of stored minutes are ignored. Returns rows stored.
create or replace function public.device_push_minutes(p_token text, p_rows jsonb)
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
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) > 200 then
    raise exception 'p_rows must be an array of at most 200 minutes';
  end if;
  insert into public.noise_minute as m (station_id, minute_start, n, seconds, laeq, lceq, lamax, lcmax,
                                        la10, la50, la90, lc10, lc50, lc90, sec_a, sec_lf, hist_a, hist_c,
                                        nz, lzeq, lzmax, lz10, lz50, lz90)
  select d.station_id, x.minute_start, x.n, x.seconds, x.laeq, x.lceq, x.lamax, x.lcmax,
         x.la10, x.la50, x.la90, x.lc10, x.lc50, x.lc90, x.sec_a, x.sec_lf, x.hist_a, x.hist_c,
         -- dBZ: kept only when every value is in range (else all null; the rest of the row is still stored)
         case when z_ok then x.nz end, case when z_ok then x.lzeq end, case when z_ok then x.lzmax end,
         case when z_ok then x.lz10 end, case when z_ok then x.lz50 end, case when z_ok then x.lz90 end
  from jsonb_to_recordset(p_rows) as x(minute_start timestamptz, n smallint, seconds smallint, laeq real, lceq real,
                                        lamax real, lcmax real, la10 real, la50 real, la90 real, lc10 real, lc50 real, lc90 real,
                                        sec_a smallint, sec_lf smallint, hist_a jsonb, hist_c jsonb,
                                        nz smallint, lzeq real, lzmax real, lz10 real, lz50 real, lz90 real)
  cross join lateral (select (x.lzeq between 0 and 160 and coalesce(x.lzmax, 0) between 0 and 160
                              and coalesce(x.lz10, 0) between 0 and 160 and coalesce(x.lz50, 0) between 0 and 160
                              and coalesce(x.lz90, 0) between 0 and 160 and coalesce(x.nz, 1) between 1 and 400) is true as z_ok) z
  where x.minute_start is not null and x.minute_start <= now() + interval '10 minutes'
    and x.minute_start = date_trunc('minute', x.minute_start)
    and x.n between 1 and 400
    and x.laeq between 0 and 160 and x.lceq between 0 and 160
    and coalesce(x.lamax, 0) between 0 and 160 and coalesce(x.lcmax, 0) between 0 and 160
    and (x.hist_a is null or jsonb_typeof(x.hist_a) = 'object') and (x.hist_c is null or jsonb_typeof(x.hist_c) = 'object')
  on conflict (station_id, minute_start) do nothing;
  get diagnostics n = row_count;
  return n;
end
$fn$;
revoke all on function public.device_push_minutes(text, jsonb) from public;
grant execute on function public.device_push_minutes(text, jsonb) to anon, authenticated, service_role;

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
                                        max_dbz, lze)
  select d.station_id, x.start_at, x.peak_at, x.max_dba, x.dbc_at_max_dba, x.max_dbc, x.dba_at_max_dbc,
         x.duration_s, x.seconds, x.lae, x.lce, x.base_dba, x.base_dbc, coalesce(x.is_event, false), left(x.ended, 20),
         case when x.max_dbz between 0 and 160 then x.max_dbz end,   -- a bad dBZ is stored as null
         case when x.lze between 0 and 200 then x.lze end
  from jsonb_to_recordset(p_rows) as x(start_at timestamptz, peak_at timestamptz, max_dba real, dbc_at_max_dba real,
                                        max_dbc real, dba_at_max_dbc real,
                                        duration_s real, seconds smallint, lae real, lce real,
                                        base_dba real, base_dbc real, is_event boolean, ended text,
                                        max_dbz real, lze real)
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
