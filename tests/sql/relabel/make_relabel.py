CASE_RULE = """case
             when dba >= 85 and dbc > 0 and dbc - dba > 15 then 'A_LF'
             when dba >= 85 then 'A'
             when dbc > 0 and dbc - dba > 15 and greatest(dba, dbc) >= 85 then 'LF'
           end"""

PREVIEW = f"""with recomputed as (
  select event_class as old_class,
         {CASE_RULE} as new_class
  from public.noise_logs
  where event_class is not null
)
select old_class,
       coalesce(new_class, '(stops counting)') as new_class,
       count(*) as events
from recomputed
group by 1, 2
order by 1, 2;"""

RELABEL = f"""with recomputed as (
  select id,
         {CASE_RULE} as new_class
  from public.noise_logs
  where event_class is not null
)
update public.noise_logs n
set event_class = r.new_class
from recomputed r
where r.id = n.id
  and n.event_class is distinct from r.new_class;"""

BACKUP = "update public.noise_logs set event_class_v1 = event_class where event_class is not null and event_class_v1 is null;"
UNDO = "update public.noise_logs set event_class = event_class_v1 where event_class_v1 is not null and event_class is distinct from event_class_v1;"

FILE = f"""-- RELABEL EXISTING EVENTS FOR THE 15 dB DELTA RULE.
-- The Pi and the page now flag a deep-rumble event when dBC is more than 15 dB above dBA (it was 10). New events follow the new rule as
-- soon as each Pi runs the new main.py. This file makes the events already in the database follow it too, so the charts and counts
-- mean one thing over the whole 14 days. It only ever DOWNGRADES events (15 is stricter than 10), using the dBA and dBC each row
-- already stores:
--   'A'    (dBA 85 or more, gap 10 or less)            stays 'A'
--   'A_LF' (dBA 85 or more, gap over 10)               stays 'A_LF' if the gap is over 15, otherwise becomes 'A' (still very loud)
--   'LF'   (under 85 dBA, gap over 10, 85+ on either)  stays 'LF' if the gap is over 15, otherwise STOPS COUNTING as an event
--
-- ORDER: (1) put the new main.py on each Pi and restart it, (2) publish the new index.html, (3) run this file. If events arrive from a
-- Pi that has not been updated yet, just run Steps 3 to 5 again later: it is safe to repeat and only touches rows that still disagree.
--
-- READ THIS ONCE: an event that stops counting becomes an ordinary reading. The nightly trim deletes ordinary readings older than 72 hours,
-- so after about three days those rows are gone for good and Step 6 (undo) cannot bring them back. Step 2 saves a copy first if you want one.
--
-- You can paste this WHOLE file: it only runs the read-only preview below. Everything that changes data is a commented step to run one at a time.

-- ===== PART 1 (read-only): what would change? Run this first. ====================================================================
{PREVIEW}

-- ===== STEPS: copy a statement WITHOUT the leading "--", in a fresh editor tab each time ==========================================
-- Step 1: a place to keep each event's original class, so the change can be undone for the next three days.
--   alter table public.noise_logs add column if not exists event_class_v1 text;
-- Step 2 (optional safety copy): the events that will stop counting. Run it, then use the editor's Download CSV button.
--   select * from public.noise_logs where event_class = 'LF' and (dbc is null or dbc <= 0 or dbc - dba <= 15) order by "timestamp";
-- Step 3: remember the original class of every event (does nothing for rows already remembered).
--   {BACKUP}
-- Step 4: apply the 15 dB rule.
{chr(10).join('--   ' + l for l in RELABEL.splitlines())}
-- Step 5: if is_exceedance is an ordinary column (not generated) it should follow the class; this does nothing when it is generated.
--   do $$
--   begin
--     if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'noise_logs'
--                and column_name = 'is_exceedance' and is_generated = 'NEVER') then
--       update public.noise_logs set is_exceedance = (event_class is not null) where is_exceedance is distinct from (event_class is not null);
--     end if;
--   end $$;
-- Check: how many events of each class are there now? (Run Part 1 again: every row should now say new_class = old_class.)
--   select event_class, count(*) from public.noise_logs where event_class is not null group by 1 order by 1;
-- Step 6 (undo, only while the demoted rows still exist, so within about three days):
--   {UNDO}
"""
open("/MHNP/src/event_class_relabel.sql", "w").write(FILE)
open("/MHNP/tests/sql/relabel/stmts.py", "w").write(f"CASE_RULE = {CASE_RULE!r}\nPREVIEW = {PREVIEW!r}\nRELABEL = {RELABEL!r}\nBACKUP = {BACKUP!r}\nUNDO = {UNDO!r}\n")
print(len(FILE), "characters written")
