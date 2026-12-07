-- Re-label the audio groups with the new rule. Run in the Supabase SQL editor.
-- Safe to re-run. Parts 1 and 2 only read; part 3 changes audio_group (and keeps the old value); part 4 undoes it.
--
-- Every event keeps the model's group scores in audio_labels. Events logged before the detector update only have
-- "scores" (an average over 3 seconds). Newer events also have "peak" (the loudest frame around the event), which
-- is used when it is there. So the new rule changes old events less than new ones: a brief pass-by is
-- diluted in an average and can't be recovered, but a lower threshold can still be applied.
--
-- The rule (same as pick_audio_group in siren_detector.py):
--   1. music, or train/aircraft, needs a score of 0.15 AND must beat the best vehicle type
--   2. otherwise the highest of motorcycle / car / truck_bus wins if it scores at least 0.05 (was 0.10)
--   3. otherwise 'car' (a vehicle or engine of unclear type counts as a car: cars, SUVs, light trucks and
--      unidentified vehicles are one group) if the generic vehicle score is at least 0.10
--   4. otherwise 'unclear'
-- Sirens are left alone.

-- 1) What would change? Events per group at different vehicle-type minimums (0.05 is the new default).
--    over_dba_threshold counts the events that reached the dBA threshold (the rest were flagged by the delta rule).
with params(vt_min) as (values (0.10::numeric), (0.07), (0.05), (0.03)),
s as (
  select n.id, n.event_class, n.audio_group as old_group,
    coalesce((n.audio_labels->'peak'->>'motorcycle')::numeric, (n.audio_labels->'scores'->>'motorcycle')::numeric, 0) as mc,
    coalesce((n.audio_labels->'peak'->>'car')::numeric,        (n.audio_labels->'scores'->>'car')::numeric,        0) as car,
    coalesce((n.audio_labels->'peak'->>'truck_bus')::numeric,  (n.audio_labels->'scores'->>'truck_bus')::numeric,  0) as tb,
    coalesce((n.audio_labels->'peak'->>'music')::numeric,      (n.audio_labels->'scores'->>'music')::numeric,      0) as music,
    coalesce((n.audio_labels->'peak'->>'rail_air')::numeric,   (n.audio_labels->'scores'->>'rail_air')::numeric,   0) as rail,
    coalesce((n.audio_labels->'peak'->>'vehicle')::numeric,    (n.audio_labels->'scores'->>'vehicle')::numeric,    0) as veh
  from public.noise_logs n
  where n.event_class is not null
    and n.is_siren is not true
    and n.audio_labels is not null
)
select p.vt_min,
       case
         when greatest(s.music, s.rail) >= 0.15 and greatest(s.music, s.rail) > greatest(s.mc, s.car, s.tb)
           then case when s.music >= s.rail then 'music' else 'rail_air' end
         when greatest(s.mc, s.car, s.tb) >= p.vt_min
           then case when s.mc >= s.car and s.mc >= s.tb then 'motorcycle' when s.car >= s.tb then 'car' else 'truck_bus' end
         when s.veh >= 0.10 then 'car'
         else 'unclear'
       end as new_group,
       count(*) as events,
       count(*) filter (where s.event_class in ('A', 'A_LF')) as over_dba_threshold
from s
cross join params p
group by 1, 2
order by 1 desc, 3 desc;

-- 2) What does the model hear first in each group? Useful for spotting sounds that deserve their own rule,
--    for example if 'Accelerating, revving, vroom' tops many 'car' events.
select n.audio_group,
       t.elem->>0 as top_class,
       count(*) as events
from public.noise_logs n
cross join lateral jsonb_array_elements(n.audio_labels->'top') with ordinality as t(elem, ord)
where n.event_class is not null
  and n.is_siren is not true
  and t.ord = 1
group by 1, 2
order by 3 desc
limit 30;

-- 3) Apply the new rule (vehicle-type minimum 0.05). The previous label is kept in audio_group_v1.
alter table public.noise_logs
  add column if not exists audio_group_v1 text;

with s as (
  select n.id, n.event_class, n.audio_group as old_group,
    coalesce((n.audio_labels->'peak'->>'motorcycle')::numeric, (n.audio_labels->'scores'->>'motorcycle')::numeric, 0) as mc,
    coalesce((n.audio_labels->'peak'->>'car')::numeric,        (n.audio_labels->'scores'->>'car')::numeric,        0) as car,
    coalesce((n.audio_labels->'peak'->>'truck_bus')::numeric,  (n.audio_labels->'scores'->>'truck_bus')::numeric,  0) as tb,
    coalesce((n.audio_labels->'peak'->>'music')::numeric,      (n.audio_labels->'scores'->>'music')::numeric,      0) as music,
    coalesce((n.audio_labels->'peak'->>'rail_air')::numeric,   (n.audio_labels->'scores'->>'rail_air')::numeric,   0) as rail,
    coalesce((n.audio_labels->'peak'->>'vehicle')::numeric,    (n.audio_labels->'scores'->>'vehicle')::numeric,    0) as veh
  from public.noise_logs n
  where n.event_class is not null
    and n.is_siren is not true
    and n.audio_labels is not null
),
r as (
  select s.id,
         case
           when greatest(s.music, s.rail) >= 0.15 and greatest(s.music, s.rail) > greatest(s.mc, s.car, s.tb)
             then case when s.music >= s.rail then 'music' else 'rail_air' end
           when greatest(s.mc, s.car, s.tb) >= 0.05
             then case when s.mc >= s.car and s.mc >= s.tb then 'motorcycle' when s.car >= s.tb then 'car' else 'truck_bus' end
           when s.veh >= 0.10 then 'car'
           else 'unclear'
         end as new_group
  from s
)
update public.noise_logs n
set audio_group_v1 = coalesce(n.audio_group_v1, n.audio_group),
    audio_group    = r.new_group
from r
where n.id = r.id
  and n.audio_group is distinct from r.new_group;

-- Check:  select audio_group, count(*) from public.noise_logs where event_class is not null and is_siren is not true group by 1 order by 2 desc;

-- 4) Undo (puts the labels from before this script back):
--   update public.noise_logs set audio_group = audio_group_v1 where audio_group_v1 is not null;
