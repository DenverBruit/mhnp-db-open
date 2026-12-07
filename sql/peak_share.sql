-- PEAK SHARE: how much of a day's sound energy comes from its loudest few minutes.
--
-- WHY: Bruitparif (Paris) found that on two Paris streets, sound above 80 dB(A) lasted only 2 to 5 minutes a day but carried
-- 23 to 37% of the day's road-noise energy. The same measure, for our monitors and for bass (dBC) too, shows how much a
-- handful of loud vehicles add. It feeds the "A few minutes, a big share" card on the Volume vs. Rumble page.
--
-- WHAT IT RETURNS, per monitor over the last p_days days (default 14, 1 to 30), from the minute summaries' 1-dB histograms
-- (research_data.sql), leaving out 15-minute slots set aside for wind or rain (weather_15min.sql):
--   days                 days of readings (minutes with data / 1440)
--   laeq, lceq           the period's energy averages
--   a85_min_per_day      minutes a day at 85 dBA or more
--   a85_share            % of the period's A-weighted sound energy from those readings
--   c85_min_per_day, c85_share     the same at 85 dBC or more
--   c90_min_per_day, c90_share     the same at 90 dBC or more
-- Read-only, public like the minute summaries. Paste the whole file and press Run. Safe to run again.

create or replace function public.peak_energy_share(p_days int default 14, p_station text default null)
returns table (station_id text, days real, laeq real, lceq real,
               a85_min_per_day real, a85_share real,
               c85_min_per_day real, c85_share real,
               c90_min_per_day real, c90_share real)
language sql
stable
security invoker
set search_path = public
as $$
  with m as (
    select n.station_id, n.minute_start, n.hist_a, n.hist_c, public.weather_slot_of(n.minute_start) as slot
    from public.noise_minute n
    where n.minute_start >= now() - make_interval(days => least(greatest(coalesce(p_days, 14), 1), 30))
      and (p_station is null or n.station_id = p_station)
  ),
  wet as (    -- each 15-minute slot judged once
    select s.station_id, s.slot
    from (select distinct station_id, slot from m) s
    where public.weather_slot_reason(s.station_id, s.slot) is not null
  ),
  dry as (
    select m.* from m
    where not exists (select 1 from wet w where w.station_id = m.station_id and w.slot = m.slot)
  ),
  bins as (
    select d.station_id, 'a' as sc, e.key::int as lvl, e.value::bigint as cnt from dry d, jsonb_each_text(d.hist_a) e
    union all
    select d.station_id, 'c', e.key::int, e.value::bigint from dry d, jsonb_each_text(d.hist_c) e
  ),
  agg as (
    select b.station_id,
           sum(cnt * power(10::float8, lvl / 10.0)) filter (where sc = 'a') as ea,
           sum(cnt) filter (where sc = 'a') as na,
           sum(cnt * power(10::float8, lvl / 10.0)) filter (where sc = 'a' and lvl >= 85) as ea85,
           sum(cnt) filter (where sc = 'a' and lvl >= 85) as na85,
           sum(cnt * power(10::float8, lvl / 10.0)) filter (where sc = 'c') as ec,
           sum(cnt) filter (where sc = 'c') as nc,
           sum(cnt * power(10::float8, lvl / 10.0)) filter (where sc = 'c' and lvl >= 85) as ec85,
           sum(cnt) filter (where sc = 'c' and lvl >= 85) as nc85,
           sum(cnt * power(10::float8, lvl / 10.0)) filter (where sc = 'c' and lvl >= 90) as ec90,
           sum(cnt) filter (where sc = 'c' and lvl >= 90) as nc90
    from bins b group by 1
  ),
  span as (select station_id, count(*) / 1440.0 as days from dry group by 1)
  select a.station_id,
         round(s.days::numeric, 2)::real,
         round((10 * log(a.ea / nullif(a.na, 0)))::numeric, 1)::real,
         round((10 * log(a.ec / nullif(a.nc, 0)))::numeric, 1)::real,
         round((coalesce(a.na85, 0) / 240.0 / nullif(s.days, 0))::numeric, 2)::real,
         round((100 * coalesce(a.ea85, 0) / nullif(a.ea, 0))::numeric, 1)::real,
         round((coalesce(a.nc85, 0) / 240.0 / nullif(s.days, 0))::numeric, 2)::real,
         round((100 * coalesce(a.ec85, 0) / nullif(a.ec, 0))::numeric, 1)::real,
         round((coalesce(a.nc90, 0) / 240.0 / nullif(s.days, 0))::numeric, 2)::real,
         round((100 * coalesce(a.ec90, 0) / nullif(a.ec, 0))::numeric, 1)::real
  from agg a join span s on s.station_id = a.station_id
  where s.days > 0
  order by 1
$$;
grant execute on function public.peak_energy_share(int, text) to anon, authenticated;

notify pgrst, 'reload schema';

-- CHECK (run on its own). Federal, Oct 26-29 2026 test data, worked out by hand: about 0.8 min/day at 85+ dBA carrying ~12%
-- of the A-weighted energy, and about 21 min/day at 85+ dBC carrying ~38% of the bass energy.
--   select * from public.peak_energy_share(14);
