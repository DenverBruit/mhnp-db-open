-- Oct band shapes: the typical sound spectrum of three kinds of pass, for the "What our meter heard" chart. Read-only function.
--
-- WHY: the site argues that dBA hides deep rumble. The band readings let it show that with measured data: the median level in each
-- of the 27 third-octave bands for loud-by-dBA passes, rumble passes and everything else. One small answer (3 groups x 27 bands),
-- so the site can fetch it through its edge cache instead of pulling every pass.
--
-- WHAT IT ADDS: one function, band_shapes(p_days). No table, no cache, no summary, no scheduled job, nothing stored: it reads
-- noise_passes (already readable by the API) when asked. A legacy sensor, or a pass without a full set of bands, is left out.
--
-- THE THREE GROUPS (every pass with bands is in exactly one; checked in this order):
--   'rumble'  the site's low-frequency rule: dBC minus dBA more than 15 dB at the bass peak, and that reading or the
--             pass's loudest dBA at 85 or more. Its levels are the bands at the pass's loudest dBC moment.
--   'dba'     reached 85 dBA and is not 'rumble'. Levels are the bands at the loudest dBA moment.
--   'rest'    every other pass with bands (75+ dBA near misses and the like). Levels at the loudest dBA moment.
-- Because 'rumble' is chosen by dBC, it is bass-heavy by construction: the chart's point is HOW the shape differs and by how
-- much, not that it differs at all. Say so next to the chart.
--
--   band_shapes(p_days int default 90)   returns one row per group x band:
--     grp text, band int (1 = 20 Hz ... 27 = 8 kHz), hz real, n_passes int (passes in the group),
--     p25 real, median real, p75 real   (dB, unweighted SPL, 125 ms, no calibration offset; see oct_bands.sql)
--   A group with fewer than 20 passes returns no rows, so a few passes never get drawn as if they were a pattern.
--   p_days looks back from now (1 to 3650); anything else is treated as 90.
--
-- Example:  select * from public.band_shapes(30) order by grp, band;
--
-- PUBLIC: aggregates only, no station, no time, no single pass. Granted to anon and authenticated like pass_counts().
--
-- WHAT TO RUN, AND IN WHAT ORDER: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again. Run it AFTER
-- oct_bands.sql (it reads the columns that file adds). Database only: no meter change; the website reads it once it is built.

create or replace function public.band_shapes(p_days int default 90)
returns table (grp text, band int, hz real, n_passes int, p25 real, median real, p75 real)
language sql
stable
set search_path = public
as $$
  with freq(band, hz) as (
    values ( 1,   20.0), ( 2,   25.0), ( 3,   31.5), ( 4,   40.0), ( 5,   50.0), ( 6,   63.0), ( 7,   80.0), ( 8,  100.0),
           ( 9,  125.0), (10,  160.0), (11,  200.0), (12,  250.0), (13,  315.0), (14,  400.0), (15,  500.0), (16,  630.0),
           (17,  800.0), (18, 1000.0), (19, 1250.0), (20, 1600.0), (21, 2000.0), (22, 2500.0), (23, 3150.0), (24, 4000.0),
           (25, 5000.0), (26, 6300.0), (27, 8000.0)
  ),
  grouped as (
    select case
             when p.dba_at_max_dbc is not null
              and p.max_dbc - p.dba_at_max_dbc > 15
              and greatest(p.max_dba, p.max_dbc) >= 85 then 'rumble'
             when p.max_dba >= 85 then 'dba'
             else 'rest'
           end as grp,
           p.bands_at_max_dba, p.bands_at_max_dbc
    from public.noise_passes p
    where p.start_at >= now() - make_interval(days => case when p_days between 1 and 3650 then p_days else 90 end)
      and p.bands_at_max_dba is not null and p.bands_at_max_dbc is not null
  ),
  chosen as (
    select g.grp, row_number() over () as pass_id,
           case when g.grp = 'rumble' then g.bands_at_max_dbc else g.bands_at_max_dba end as arr
    from grouped g
  ),
  counts as (select grp, count(*)::int as n from chosen group by grp having count(*) >= 20),
  unpacked as (
    select c.grp, b.band::int as band, b.val::real as level_db
    from chosen c
    join counts n using (grp)
    cross join lateral jsonb_array_elements_text(c.arr) with ordinality as b(val, band)
  )
  select u.grp, u.band, f.hz::real, n.n, 
         percentile_cont(0.25) within group (order by u.level_db)::real,
         percentile_cont(0.5)  within group (order by u.level_db)::real,
         percentile_cont(0.75) within group (order by u.level_db)::real
  from unpacked u
  join counts n using (grp)
  join freq f on f.band = u.band
  group by u.grp, u.band, f.hz, n.n
  order by u.grp, u.band;
$$;

comment on function public.band_shapes(int) is 'Oct research and the Volume vs. Rumble chart: median and middle-50% level in each of the 27 third-octave bands for rumble, dba and rest passes over the last p_days. Aggregates only; groups under 20 passes return nothing.';

revoke all on function public.band_shapes(int) from public;
grant execute on function public.band_shapes(int) to anon, authenticated, service_role;
