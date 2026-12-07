-- MERGE OLD "VEHICLE" LABELS INTO "CAR". Cars, SUVs, light trucks and vehicles the model cannot place are now one group, because they
-- follow the same noise rules. New events from a monitor running the new siren_detector.py never get the label 'vehicle'. This file moves the
-- older events that have it into the car group, so the counts and the bars agree. (The website already counts old 'vehicle' rows as cars even
-- before you run this, so there is no hurry.)
--
-- You can paste this WHOLE file: it only runs the read-only preview. The changes are commented steps to run one at a time.

-- ===== PART 1 (read-only): how many events carry each audio label right now? ===========================================================
select coalesce(audio_group, '(no label)') as audio_group, count(*) as events
from public.noise_logs
where event_class is not null and is_siren is not true
group by 1
order by 2 desc;

-- ===== STEPS: copy a statement WITHOUT the leading "--", in a fresh editor tab each time ================================================
-- Step 1: a place to keep the original label, so this can be undone.
--   alter table public.noise_logs add column if not exists audio_group_v2 text;
-- Step 2: remember the label of the rows about to change (does nothing for rows already remembered).
--   update public.noise_logs set audio_group_v2 = audio_group where audio_group = 'vehicle' and audio_group_v2 is null;
-- Step 3: merge.
--   update public.noise_logs set audio_group = 'car' where audio_group = 'vehicle';
-- Check: run Part 1 again. There should be no 'vehicle' row.
-- Step 4 (undo): puts the remembered 'vehicle' label back on exactly the rows Step 3 changed.
--   update public.noise_logs set audio_group = audio_group_v2 where audio_group_v2 = 'vehicle' and audio_group = 'car';
