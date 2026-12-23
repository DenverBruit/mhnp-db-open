-- Pass sound score (research): how bass-heavy each pass sounded, scored second by second from its stored band series.
-- (Dec 21 2026: first written as a view; on the live data the view timed out even with a filter, because the filter is not
-- pushed through the per-second grouping, so it is a function that takes the station and the time window and filters first.)
--
-- WHY: a modified exhaust shows up as a broad hump at 50-160 Hz (and sometimes a narrow low tone) that dBA barely counts. The first
-- draft flag (project note "modified exhaust flag draft v0", Dec 21 2026) scored one snapshot of bands at the loudest-dBC instant,
-- which can land on the wrong vehicle in a blended pass. This function scores every second of the pass and keeps the best second.
-- Research only: nothing on the site, in the public CSV, in an event rule or in a 311 report uses it. NOT a finding about any vehicle.
--
-- WHAT IT ADDS (nothing existing changes, NO new table, cache or job: it is a function that reads noise_pass_series, which only
-- passes recorded with OCT_SERIES=1 or "all" have):
--   pass_sound_score(station, from, to)
--                            one row per pass that has a series, started between from (inclusive) and to (exclusive):
--                            station_id, start_at, seconds_used, bass_score, tone_score, best_t_s, flag_v0.
--                            Per second of the pass (the readings of that whole second, powers averaged):
--                              loudness  = C-weighted power sum of the 27 bands (the series keeps no dBC, so it is rebuilt)
--                              bass      = 50-160 Hz bands (power sum, 6 bands) minus 500 Hz-2 kHz bands (power sum, 7 bands), dB
--                              tone      = over the bands 50-250 Hz (8 bands) the largest (band minus the mean of its two neighbours), dB
--                            Only seconds within 10 dB of the pass's loudest second (by that loudness) count.
--                            bass_score / tone_score = the highest of each over those seconds; seconds_used = how many counted;
--                            best_t_s = start of the second with the highest bass_score; flag_v0 = bass_score >= 9 or tone_score >= 14.
--                            The 9 and 14 dB cutoffs are the DRAFT v0 values tuned on the Dec 20 2026 session: they are a
--                            position on a continuum (overnight passes show no gap between ordinary and bass-heavy), not a verdict,
--                            and the owner plans to set the real cutoff from estimated indoor perception. Use bass_score and
--                            tone_score; treat flag_v0 as a convenience.
--                            Levels are unweighted dB SPL with no calibration offset (same as oct_bands.sql), and the 20-31.5 Hz
--                            bands are not used. Read-only, security invoker (it only reads the public series). Ask for a window of a few days at a time.
--
-- Example, the ten most bass-heavy passes of one meter:
--     select * from public.pass_sound_score('bench-zero', now() - interval '2 days', now()) order by bass_score desc limit 10;
--
-- WHAT TO RUN, AND IN WHAT ORDER: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again. Run it AFTER
-- oct_band_series.sql (it reads that file's view). If the earlier view version was run, this file drops it. Database only: no meter or website change.

drop view if exists public.noise_pass_sound_score;

create or replace function public.pass_sound_score(p_station text, p_from timestamptz, p_to timestamptz)
returns table (station_id text, start_at timestamptz, seconds_used int, bass_score numeric, tone_score numeric, best_t_s int, flag_v0 boolean)
language sql stable
set search_path = public, pg_temp
as $fn$
with cw(band, w) as (
  -- C-weighting by third-octave band, 20 Hz to 8 kHz (dB)
  values ( 1, -6.2), ( 2, -4.4), ( 3, -3.0), ( 4, -2.0), ( 5, -1.3), ( 6, -0.8), ( 7, -0.5), ( 8, -0.3), ( 9, -0.2),
         (10, -0.1), (11,  0.0), (12,  0.0), (13,  0.0), (14,  0.0), (15,  0.0), (16,  0.0), (17,  0.0), (18,  0.0),
         (19,  0.0), (20,  0.0), (21, -0.2), (22, -0.3), (23, -0.5), (24, -0.8), (25, -1.3), (26, -2.0), (27, -3.0)
),
b as (          -- the window first, so only these passes are read
  select * from public.noise_pass_series_bands
  where noise_pass_series_bands.station_id = p_station and noise_pass_series_bands.start_at >= p_from and noise_pass_series_bands.start_at < p_to
),
sec as (          -- one level per pass x whole second x band (powers averaged)
  select b.station_id, b.start_at, floor(b.t_s)::int as s, b.band,
         10 * log(avg(power(10::float8, b.level_db / 10.0))) as l
  from b
  group by b.station_id, b.start_at, floor(b.t_s)::int, b.band
),
tone as (         -- strongest narrow peak in 50-250 Hz of each second
  select a.station_id, a.start_at, a.s,
         max(a.l - (lo.l + hi.l) / 2.0) as tone_db
  from sec a
  join sec lo on lo.station_id = a.station_id and lo.start_at = a.start_at and lo.s = a.s and lo.band = a.band - 1
  join sec hi on hi.station_id = a.station_id and hi.start_at = a.start_at and hi.s = a.s and hi.band = a.band + 1
  where a.band between 5 and 12
  group by a.station_id, a.start_at, a.s
),
per_sec as (
  select x.station_id, x.start_at, x.s,
         10 * log(sum(power(10::float8, (x.l + cw.w) / 10.0))) as loud_c,
         10 * log(sum(power(10::float8, x.l / 10.0)) filter (where x.band between 5 and 10))
           - 10 * log(sum(power(10::float8, x.l / 10.0)) filter (where x.band between 15 and 21)) as bass_db
  from sec x
  join cw on cw.band = x.band
  group by x.station_id, x.start_at, x.s
),
scored as (
  select p.station_id, p.start_at, p.s, p.bass_db, t.tone_db,
         p.loud_c - max(p.loud_c) over (partition by p.station_id, p.start_at) as rel_db
  from per_sec p
  join tone t using (station_id, start_at, s)
)
select sc.station_id,
       sc.start_at,
       count(*)::int,
       round(max(sc.bass_db)::numeric, 1),
       round(max(sc.tone_db)::numeric, 1),
       (array_agg(sc.s order by sc.bass_db desc))[1]::int,
       (max(sc.bass_db) >= 9 or max(sc.tone_db) >= 14)
from scored sc
where sc.rel_db >= -10
group by sc.station_id, sc.start_at;
$fn$;

comment on function public.pass_sound_score(text, timestamptz, timestamptz) is 'Oct research: per pass of one station started in a time window, the best second of bass excess (50-160 Hz over 500 Hz-2 kHz) and of narrow low tone (50-250 Hz), over seconds within 10 dB of the loudest by C-weighted level. flag_v0 = bass_score >= 9 or tone_score >= 14 (draft cutoffs, a position on a continuum, not a verdict). Needs the pass series (OCT_SERIES). See sql/pass_sound_score.sql.';
revoke all on function public.pass_sound_score(text, timestamptz, timestamptz) from public, anon, authenticated;
grant execute on function public.pass_sound_score(text, timestamptz, timestamptz) to anon, authenticated, service_role;
