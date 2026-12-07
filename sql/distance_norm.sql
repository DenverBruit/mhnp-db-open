-- DISTANCE-NORMALIZED PEAKS: every loud pass's peak as if the monitor were 50 ft from the lane (and at 7.6 m, the distance
-- vehicle noise certification and Paris's Hydre noise radar use), so monitors at different distances can be compared.
--
-- HOW: a single passing vehicle's peak falls about 6 dB each time the distance doubles (20 x log10 of the distance ratio).
-- Each monitor's distance from the microphone to the center of the nearest travel lane is stations.sensor_distance_ft.
--   peak at 50 ft  = measured peak + 20 x log10(sensor_distance_ft / 50)
--   peak at 7.6 m  = measured peak + 20 x log10(sensor_distance_ft / 24.9)      (7.6 m = 24.9 ft)
-- A monitor at 50 ft gets +0 dB at 50 ft and about +6 dB at 7.6 m; one at 100 ft gets +6 dB and +12 dB.
--
-- LIMITS (also in the data dictionary):
--   * Peaks of single vehicles only. NOT for averages (Leq, L90, minute summaries): steady traffic on a road behaves more
--     like a line of sources and falls about 3 dB per doubling, so those can't be shifted this way.
--   * Fair between roughly 25 and 100 ft in the open. Walls, fences, parked trucks and building reflections add error;
--     a far lane is farther away than the distance stored, so its vehicles are under-corrected.
--   * It does NOT change what counts as an event. The monitor applies 85 dBA and the rumble rule to what it hears. A monitor
--     much farther than 50 ft would need its own thresholds lowered to match (a main.py change, before such a monitor goes up).
--
-- Read-only: one function and one view, public like research_passes. Needs passes.sql and stations.sensor_distance_ft.
-- Paste the whole file and press Run. Safe to run again.

create or replace function public.distance_adjust_db(p_station text, p_ref_ft real default 50)
returns real
language sql
stable
security invoker
set search_path = public
as $$
  select case when s.sensor_distance_ft > 0 and p_ref_ft > 0
              then round((20 * log(s.sensor_distance_ft::numeric / p_ref_ft::numeric))::numeric, 2)::real end
  from public.stations s where s.id = p_station
$$;
grant execute on function public.distance_adjust_db(text, real) to anon, authenticated;

create or replace view public.research_passes_normalized with (security_invoker = true) as
select r.*,
       s.sensor_distance_ft as distance_ft,
       round((r.max_dba + public.distance_adjust_db(r.station_id, 50))::numeric, 1)::real   as max_dba_50ft,
       round((r.max_dbc + public.distance_adjust_db(r.station_id, 50))::numeric, 1)::real   as max_dbc_50ft,
       round((r.max_dba + public.distance_adjust_db(r.station_id, 24.9))::numeric, 1)::real as max_dba_7_6m,
       round((r.max_dbc + public.distance_adjust_db(r.station_id, 24.9))::numeric, 1)::real as max_dbc_7_6m
from public.research_passes r
left join public.stations s on s.id = r.station_id;
comment on view public.research_passes_normalized is 'research_passes plus each pass''s peak corrected to 50 ft and to 7.6 m from the lane (single-vehicle peaks only; see distance_norm.sql).';
grant select on public.research_passes_normalized to anon, authenticated;

notify pgrst, 'reload schema';

-- CHECK (run on its own): Federal is stored at 50 ft, so the 50 ft columns equal the measured ones and 7.6 m adds about 6 dB.
--   select public.distance_adjust_db('meter-01', 50) as to_50ft, public.distance_adjust_db('meter-01', 24.9) as to_7_6m;
--   select start_at, max_dba, max_dba_50ft, max_dba_7_6m from public.research_passes_normalized
--   where station_id = 'meter-01' order by start_at desc limit 5;
