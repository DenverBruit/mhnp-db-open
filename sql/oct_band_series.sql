-- Oct band series: every band reading of a pass, kept in its own table (public read-only).
--
-- WHY: oct_bands.sql keeps the 27 third-octave levels at only two instants of a pass (its dBA peak and its dBC peak). With
-- OCT_SERIES=1 an Oct meter keeps all of them, about four a second while the sound is loud enough to read bands, so the spectrum
-- can be followed through the pass: how the rumble builds and fades, a low note climbing as a vehicle accelerates, two vehicles
-- in a row. Research only: nothing on the site, in the public CSV, in an event rule or in a 311 report uses it.
--
-- WHAT IT ADDS (nothing existing changes):
--   noise_pass_series          one row per pass that has a series, keyed like noise_passes (station_id, start_at). readings is a
--                              jsonb array of readings, each [q, l1 ... l27]: q = quarter-seconds since the pass's start_at
--                              (4 a second), l1 ... l27 = the 27 levels, lowest band first, unweighted dB SPL, 125 ms average,
--                              no calibration offset (same as oct_bands.sql). Deleted with its pass (on delete cascade).
--                              PUBLIC read-only (Dec 9 2026, owner's call: the passes it belongs to are already public): row security
--                              on, one select policy for anon and authenticated, granted with grant_api_access(..., '{select}').
--                              Only the pass upload (device_push_passes, which runs as its owner) can write to it.
--   _clean_series()            the check: 1 to 2400 readings, each exactly 28 numbers, q a whole number from 0 to 2400, every
--                              level from 0 to 160. A bad series is stored as nothing, never a reason to refuse the pass.
--   device_push_passes()       re-created: identical to the version in oct_bands.sql, plus it stores the series (the pass row's
--                              bands_series key) in noise_pass_series. A copy of a pass already stored adds its series if the
--                              table has none for it yet, and otherwise changes nothing. Returns passes stored, as before.
--   noise_pass_series_bands    a read-only view: one row per pass x reading x band: station_id, start_at, t_s (seconds since the
--                              pass started), band 1 to 27, hz (the third-octave centre frequency, 20 to 8000), level_db.
--                              Public read-only like the table (security_invoker, select granted to the API roles). Stores nothing.
--
-- Example, how the 63 Hz band moved through each pass of one meter:
--     select station_id, start_at, t_s, level_db from public.noise_pass_series_bands
--     where station_id = 'meter-01' and hz = 63 order by start_at, t_s;
--
-- Size: about 28 numbers per reading, a pass is typically 4 to 5 seconds, so roughly 3 KB per recorded pass: about 20 to 35 MB a
-- month for ONE Oct meter at a busy spot. Meant for a research meter. Delete a pass and its series goes with it; to clear every
-- series and keep the passes: truncate public.noise_pass_series;
--
-- WHAT TO RUN, AND IN WHAT ORDER: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again. Run it
-- AFTER oct_bands.sql (it replaces that file's pass upload function). If passes.sql, dbz.sql or oct_bands.sql is run again later,
-- run this one again after it (whats_installed.sql flags it).
-- When several parts change: database (this file) first, then the meter (bash update.sh, then OCT_BANDS=1 and OCT_SERIES=1 in
-- .env on the Oct meter, restart), then the website (nothing changes). A meter on the new code before this file is run keeps
-- working, but the series it uploads in the meantime is dropped.

-- ===== The table =============================================================================================================
create table if not exists public.noise_pass_series (
  station_id  text        not null,
  start_at    timestamptz not null,
  readings    jsonb       not null,
  received_at timestamptz not null default now(),
  primary key (station_id, start_at),
  foreign key (station_id, start_at) references public.noise_passes (station_id, start_at) on delete cascade
);
comment on table public.noise_pass_series is 'Oct research: every third-octave band reading of a pass, [quarter-seconds since start_at, 27 levels] each, unweighted dB SPL, 125 ms. Public read-only. See noise_pass_series_bands.';
alter table public.noise_pass_series enable row level security;
-- Public read-only: reset what default privileges may have handed out, grant select on purpose, one select policy. Nobody but the
-- upload function (running as its owner) and the service role can write.
revoke all on public.noise_pass_series from public, anon, authenticated;
select public.grant_api_access('public.noise_pass_series', '{select}');
drop policy if exists "public can read pass series" on public.noise_pass_series;
create policy "public can read pass series" on public.noise_pass_series for select to anon, authenticated using (true);

-- ===== Check =================================================================================================================
create or replace function public._clean_series(p_series jsonb)
returns jsonb
language sql immutable
set search_path = public, pg_temp
as $fn$
  select case
    when p_series is not null and jsonb_typeof(p_series) = 'array' and jsonb_array_length(p_series) between 1 and 2400
         and not exists (
           select 1 from jsonb_array_elements(p_series) r
           where not (case
             when jsonb_typeof(r) <> 'array' then false
             when jsonb_array_length(r) <> 28 then false
             when jsonb_typeof(r -> 0) <> 'number' then false
             when not ((r ->> 0)::numeric between 0 and 2400 and (r ->> 0)::numeric = trunc((r ->> 0)::numeric)) then false
             else not exists (
               select 1 from jsonb_array_elements(r) with ordinality e(v, i)
               where e.i > 1 and not (case when jsonb_typeof(e.v) = 'number' then (e.v #>> '{}')::numeric between 0 and 160
                                           else false end))
           end))
    then p_series
  end
$fn$;
-- Used only inside device_push_passes (which runs as its owner), so nobody is granted it.
revoke all on function public._clean_series(jsonb) from public, anon, authenticated;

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

-- ===== View ==================================================================================================================
create or replace view public.noise_pass_series_bands
with (security_invoker = true) as
with freq(band, hz) as (
  values ( 1,   20.0), ( 2,   25.0), ( 3,   31.5), ( 4,   40.0), ( 5,   50.0), ( 6,   63.0), ( 7,   80.0), ( 8,  100.0),
         ( 9,  125.0), (10,  160.0), (11,  200.0), (12,  250.0), (13,  315.0), (14,  400.0), (15,  500.0), (16,  630.0),
         (17,  800.0), (18, 1000.0), (19, 1250.0), (20, 1600.0), (21, 2000.0), (22, 2500.0), (23, 3150.0), (24, 4000.0),
         (25, 5000.0), (26, 6300.0), (27, 8000.0)
)
select s.station_id,
       s.start_at,
       ((r.rd ->> 0)::numeric / 4)::real as t_s,
       f.band,
       f.hz::real as hz,
       e.v::real as level_db
from public.noise_pass_series s
cross join lateral jsonb_array_elements(s.readings) as r(rd)
cross join lateral jsonb_array_elements_text(r.rd) with ordinality as e(v, i)
join freq f on f.band = e.i - 1
where e.i > 1;

comment on view public.noise_pass_series_bands is 'Oct research: one row per pass x reading x third-octave band (t_s = seconds since the pass started, hz 20 to 8000, unweighted dB SPL, 125 ms), unpacked from noise_pass_series. Public read-only. Nothing stored.';
revoke all on public.noise_pass_series_bands from public, anon, authenticated;
grant select on public.noise_pass_series_bands to anon, authenticated;
