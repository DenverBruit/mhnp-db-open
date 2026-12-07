-- VEHICLE-CORRIDOR RULE FOR EVENTS ALREADY LOGGED. Run in the Supabase SQL editor.
-- Matches siren_detector.py labels v3: at a monitor beside an arterial, an event the model can't place counts as a vehicle
-- ('car' = cars, light trucks and motorcycles) unless the model clearly hears something else.
--
-- New events from a Pi running the new siren_detector.py are labelled this way already. This file is only for the
-- events logged before that. You can paste the WHOLE file: Part 1 only reads. Parts 2-4 are commented steps.
--
-- Old events don't carry a 'not_vehicle' score, so this uses the model's five top classes: an 'unclear' event stays
-- 'unclear' only if one of those is a clearly non-vehicle sound (voices, crowd, dogs, birds, wind, thunder, rain,
-- door, slam, knock, jackhammer) scoring at least 0.30.

-- ===== PART 1 (read-only): what would move? ===========================================================================
with u as (
  select n.id, n.station_id, n.event_class,
         exists (
           select 1 from jsonb_array_elements(coalesce(n.audio_labels->'top', '[]'::jsonb)) t(e)
           where (t.e->>1)::numeric >= 0.30
             and t.e->>0 in ('Speech', 'Child speech, kid speaking', 'Shout', 'Yell', 'Children shouting', 'Crowd',
                             'Dog', 'Bark', 'Yip', 'Howl', 'Bird', 'Bird vocalization, bird call, bird song',
                             'Wind', 'Wind noise (microphone)', 'Thunderstorm', 'Thunder', 'Rain', 'Rain on surface',
                             'Door', 'Slam', 'Knock', 'Jackhammer')
         ) as heard_other
  from public.noise_logs n
  where n.event_class is not null and n.is_siren is not true and n.audio_group = 'unclear'
)
select station_id,
       count(*) filter (where not heard_other) as would_become_vehicle,
       count(*) filter (where heard_other)     as stays_unclear,
       count(*)                                as unclear_now
from u group by 1 order by 1;

-- What does the model hear first in the events that STAY unclear? (worth a look before applying)
--   select t.e->>0 as top_class, count(*) from public.noise_logs n
--   cross join lateral jsonb_array_elements(n.audio_labels->'top') with ordinality t(e, ord)
--   where n.audio_group = 'unclear' and n.is_siren is not true and t.ord = 1 group by 1 order by 2 desc limit 20;

-- ===== STEPS: copy a statement WITHOUT the leading "--", one at a time ================================================
-- Step 2: a place to keep the old label, so this can be undone.
--   alter table public.noise_logs add column if not exists audio_group_v3 text;
--
-- Step 3: apply (meter-01 only; add other corridor stations to the list as they come online).
--   update public.noise_logs n
--   set audio_group_v3 = coalesce(n.audio_group_v3, n.audio_group),
--       audio_group    = 'car',
--       audio_labels   = coalesce(n.audio_labels, '{}'::jsonb) || '{"basis": "site"}'::jsonb
--   where n.event_class is not null and n.is_siren is not true and n.audio_group = 'unclear'
--     and n.station_id in ('meter-01')
--     and not exists (
--       select 1 from jsonb_array_elements(coalesce(n.audio_labels->'top', '[]'::jsonb)) t(e)
--       where (t.e->>1)::numeric >= 0.30
--         and t.e->>0 in ('Speech', 'Child speech, kid speaking', 'Shout', 'Yell', 'Children shouting', 'Crowd',
--                         'Dog', 'Bark', 'Yip', 'Howl', 'Bird', 'Bird vocalization, bird call, bird song',
--                         'Wind', 'Wind noise (microphone)', 'Thunderstorm', 'Thunder', 'Rain', 'Rain on surface',
--                         'Door', 'Slam', 'Knock', 'Jackhammer'));
-- Check: run Part 1 again; would_become_vehicle should be 0 for meter-01.
--
-- Step 4 (undo):
--   update public.noise_logs set audio_group = audio_group_v3, audio_labels = audio_labels - 'basis'
--   where audio_group_v3 = 'unclear' and audio_group = 'car';
