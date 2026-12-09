-- Oct third-octave bands, one row per pass x band: a read-only view for research queries.
--
-- WHY: oct_bands.sql stores each pass's 27 band levels as a jsonb array (position 1 = 20 Hz ... position 27 = 8 kHz). That is
-- compact, but to compare bands across passes or meters you must know the frequency of each position. This view unpacks the
-- arrays into rows with the centre frequency in plain numbers, so a query can say "hz between 40 and 100" and average, rank or
-- chart the result without keeping a frequency list on the side.
--
-- WHAT IT ADDS: one view, noise_pass_bands. No table, no cache, no summary, no scheduled job, no new column, nothing stored: it
-- reads noise_passes at the moment you ask. Nothing existing changes. A legacy sensor, a Pi with OCT_BANDS off, or a pass with no
-- complete set of bands simply has no rows here (that is also how to tell an Oct pass from any other: it has band rows).
--
--   noise_pass_bands   station_id, start_at   the pass (same key as noise_passes)
--                      at_peak_of             'dba' or 'dbc': which peak reading the levels were taken at
--                      band                   1 to 27, lowest first (the sensor's registers 0x64 to 0x99)
--                      hz                     the third-octave centre frequency: 20, 25, 31.5 ... 8000
--                      level_db               unweighted dB SPL, 125 ms average, no calibration offset (see oct_bands.sql)
--
-- Example, the average low-frequency shape of the loudest passes at one meter:
--     select hz, round(avg(level_db)::numeric, 1)
--     from public.noise_pass_bands b join public.noise_passes p using (station_id, start_at)
--     where station_id = 'meter-01' and at_peak_of = 'dbc' and p.max_dbc >= 95 group by hz order by hz;
--
-- PUBLIC (Dec 9 2026, owner's call: there is no reason to keep band data private; the pass rows and their band arrays were already
-- readable through the API). The view runs with the asker's rights (security_invoker), so it shows exactly what noise_passes shows
-- to that asker, and anon and authenticated are granted read-only access to it. Read-only: nothing here can change data.
--
-- WHAT TO RUN, AND IN WHAT ORDER: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again. Run it
-- AFTER oct_bands.sql (it reads the columns that file adds). Database only: no meter and no website change.

create or replace view public.noise_pass_bands
with (security_invoker = true) as
with freq(band, hz) as (
  values ( 1,   20.0), ( 2,   25.0), ( 3,   31.5), ( 4,   40.0), ( 5,   50.0), ( 6,   63.0), ( 7,   80.0), ( 8,  100.0),
         ( 9,  125.0), (10,  160.0), (11,  200.0), (12,  250.0), (13,  315.0), (14,  400.0), (15,  500.0), (16,  630.0),
         (17,  800.0), (18, 1000.0), (19, 1250.0), (20, 1600.0), (21, 2000.0), (22, 2500.0), (23, 3150.0), (24, 4000.0),
         (25, 5000.0), (26, 6300.0), (27, 8000.0)
)
select p.station_id,
       p.start_at,
       w.at_peak_of,
       f.band,
       f.hz::real as hz,
       b.val::real as level_db
from public.noise_passes p
cross join lateral (values ('dba', p.bands_at_max_dba), ('dbc', p.bands_at_max_dbc)) as w(at_peak_of, arr)
cross join lateral jsonb_array_elements_text(w.arr) with ordinality as b(val, band)
join freq f on f.band = b.band
where w.arr is not null;

comment on view public.noise_pass_bands is 'Oct research: one row per pass x third-octave band (hz 20 to 8000, unweighted dB SPL, 125 ms), unpacked from noise_passes.bands_at_max_dba / bands_at_max_dbc. Public read-only (security_invoker). Nothing stored.';

-- Default privileges can hand new public objects to the API roles in unknown ways: reset, then grant read-only on purpose.
revoke all on public.noise_pass_bands from public, anon, authenticated;
grant select on public.noise_pass_bands to anon, authenticated;
