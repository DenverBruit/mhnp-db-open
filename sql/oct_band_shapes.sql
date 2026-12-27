-- Oct band shapes: the typical sound spectrum of three kinds of pass, for the "What our meter heard" chart. Read-only function.
--
-- WHY: the site argues that dBA hides deep rumble. The band readings let it show that with measured data: the median level in each
-- of the 27 third-octave bands for loud-by-dBA passes, rumble passes and everything else. One small answer (3 groups x 27 bands),
-- so the site can fetch it through its edge cache instead of pulling every pass.
--
-- WHAT IT ADDS: one function, band_shapes(p_days, p_since, p_groups). No table, no cache, no summary, no scheduled job, nothing stored: it reads
-- noise_passes and weather_aside (both already readable by the API) when asked. A legacy sensor, or a pass without a full set of
-- bands, is left out.
--
-- WHICH PASSES COUNT (changed Dec 20 2026; before, every pass with bands in the last p_days counted):
--   * Only passes from p_since on. The default, 2026-12-18 07:00 UTC (midnight starting Dec 18, Denver), leaves out everything up
--     to Dec 17: the first weeks were indoors, and Dec 17 was calibration testing (the microphone membrane was sealed that night,
--     10:30 PM). Before the seal its 63-100 Hz bands read about 12 dB low, so earlier passes would pull the bass medians down and
--     mix different set-ups. The window is the later of "last p_days" and p_since, so it never reaches back before then.
--   * Passes in a 15-minute slot set aside for wind or rain (weather_aside, the rule every count on the site uses) are left out.
--   * The 20, 25 and 31.5 Hz bands read about 55-62 dB for every kind of pass, most likely the sensor's own noise floor, so they are
--     still returned (the data is honest about what the sensor said) but the site marks them rather than reading them as sound.
--
-- THE THREE GROUPS (every pass with bands is in exactly one; checked in this order):
--   'rumble'  the site's low-frequency rule: dBC minus dBA more than 15 dB at the bass peak, and that reading or the
--             pass's loudest dBA at 85 or more. Its levels are the bands at the pass's loudest dBC moment.
--   'dba'     reached 85 dBA and is not 'rumble'. Levels are the bands at the loudest dBA moment.
--   'rest'    every other pass with bands (75+ dBA near misses and the like). Levels at the loudest dBA moment.
-- Because 'rumble' is chosen by dBC, it is bass-heavy by construction: the chart's point is HOW the shape differs and by how
-- much, not that it differs at all. Say so next to the chart.
--
--   band_shapes(p_days int default 90, p_since timestamptz default '2026-12-18 07:00:00+00', p_groups text[] default null)   returns one row per group x band:
--     grp text, band int (1 = 20 Hz ... 27 = 8 kHz), hz real, n_passes int (passes in the group),
--     p25 real, median real, p75 real   (dB, unweighted SPL, 125 ms, no calibration offset; see oct_bands.sql),
--     first_day date, last_day date     (Denver days of the earliest and latest pass in the group, so the site can say what it covers)
--   A group with fewer than 20 passes returns no rows, so a few passes never get drawn as if they were a pattern.
--   p_days looks back from now (1 to 3650); anything else is treated as 90.
--   p_groups limits the answer to some groups, e.g. '{rumble}' (null = all three). The 'rest' group is most of the passes, so asking
--   only for the group a page draws is several times faster; the other groups' numbers do not change.
--
-- Example:  select * from public.band_shapes(30) order by grp, band;
--
-- PUBLIC: aggregates only, no station, no single pass; the only times are the first and last day of each group. Granted to anon and
-- authenticated like pass_counts().
--
-- SPEED (Dec 27 2026): the anonymous API role is cut off after 3 seconds. The weather test used to call in_weather_set_aside() for every pass
-- (about 1.1 s of the 2.1 s total, and growing every day), so the site's calls failed with a 500. It is now a plain anti-join on the same
-- 15-minute slot (about 0.04 s). Same answer; only the speed changed.
--
-- WHAT TO RUN, AND IN WHAT ORDER: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again. Run it AFTER
-- oct_bands.sql (it reads the columns that file adds) and speedup.sql (weather_aside). Database only: no meter change. It replaces the
-- earlier one-argument band_shapes(int) (the result gained two columns, so the old one is dropped first); run this BEFORE the website
-- change that reads first_day and last_day. Until the website is updated it keeps working: it passes only p_days.

drop function if exists public.band_shapes(int);
drop function if exists public.band_shapes(int, timestamptz);   -- the default start changed Dec 20 (evening); grants are re-made below
drop function if exists public.band_shapes(int, timestamptz, text[]);   -- p_groups added Dec 27
create or replace function public.band_shapes(p_days int default 90, p_since timestamptz default '2026-12-18 07:00:00+00', p_groups text[] default null)
returns table (grp text, band int, hz real, n_passes int, p25 real, median real, p75 real, first_day date, last_day date)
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
    select x.grp, x.bands_at_max_dba, x.bands_at_max_dbc, x.start_at
    from (select case
                   when p.dba_at_max_dbc is not null
                    and p.max_dbc - p.dba_at_max_dbc > 15
                    and greatest(p.max_dba, p.max_dbc) >= 85 then 'rumble'
                   when p.max_dba >= 85 then 'dba'
                   else 'rest'
                 end as grp,
                 p.bands_at_max_dba, p.bands_at_max_dbc, p.start_at, p.station_id
          from public.noise_passes p
          where p.start_at >= greatest(now() - make_interval(days => case when p_days between 1 and 3650 then p_days else 90 end),
                                       coalesce(p_since, '-infinity'::timestamptz))
            and p.bands_at_max_dba is not null and p.bands_at_max_dbc is not null) x
    where (p_groups is null or x.grp = any(p_groups))
      and not exists (select 1 from public.weather_aside w          -- same test as in_weather_set_aside(), written out: the function
                      where w.station_id = x.station_id              -- cannot be inlined, and calling it once per pass took over a second,
                        and w.slot_start = to_timestamp(floor(extract(epoch from x.start_at) / 900) * 900))   -- near the API's 3 s limit
  ),
  chosen as (
    select g.grp, g.start_at, row_number() over () as pass_id,
           case when g.grp = 'rumble' then g.bands_at_max_dbc else g.bands_at_max_dba end as arr
    from grouped g
  ),
  counts as (
    select grp, count(*)::int as n,
           (min(start_at) at time zone 'America/Denver')::date as first_day,
           (max(start_at) at time zone 'America/Denver')::date as last_day
    from chosen group by grp having count(*) >= 20
  ),
  unpacked as (
    select c.grp, b.band::int as band, b.val::real as level_db
    from chosen c
    join counts n using (grp)
    cross join lateral jsonb_array_elements_text(c.arr) with ordinality as b(val, band)
  )
  select u.grp, u.band, f.hz::real, n.n, 
         percentile_cont(0.25) within group (order by u.level_db)::real,
         percentile_cont(0.5)  within group (order by u.level_db)::real,
         percentile_cont(0.75) within group (order by u.level_db)::real,
         n.first_day, n.last_day
  from unpacked u
  join counts n using (grp)
  join freq f on f.band = u.band
  group by u.grp, u.band, f.hz, n.n, n.first_day, n.last_day
  order by u.grp, u.band;
$$;

comment on function public.band_shapes(int, timestamptz, text[]) is 'Oct research and the Volume vs. Rumble chart: median and middle-50% level in each of the 27 third-octave bands for rumble, dba and rest passes over the last p_days, from p_since on (default: from Dec 18 2026, after the calibration testing), wind and rain slots left out, with the first and last Denver day of each group. Aggregates only; groups under 20 passes return nothing.';

revoke all on function public.band_shapes(int, timestamptz, text[]) from public;
grant execute on function public.band_shapes(int, timestamptz, text[]) to anon, authenticated, service_role;
