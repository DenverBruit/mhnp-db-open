-- Re-apply today's loud-event rule to older events.
--
-- Why: early events (late Sept to early Oct 2026) were flagged under the old rule, dBC - dBA > 10.
-- The rule is now dBC - dBA > 15, with dBA or dBC at 85 or more, or simply dBA at 85 or more.
-- Old events that don't meet today's rule inflate those days' counts. This removes them, and turns
-- "very loud + intense rumble" events whose difference was only 10-15 dB into plain "very loud".
-- Events that still qualify, and ordinary (non-event) readings, are not touched.
--
-- It also removes everything recorded before Sept 29, 2026 (Denver time) at every station: Sept 27-28 was
-- setup testing (meter-01 and meter-02), including those days' hourly summaries and audio samples.
--
-- Run it in the Supabase SQL editor in two steps:
--   PART 1 is read-only: day by day, what each day's counts are now and what they'll be after.
--   PART 2 backs up the affected rows, then applies the change, all in one transaction.
-- Undo notes are at the end.

-- Today's rule, written out once (Part 2 repeats it):
--   very loud       : dba >= 85
--   intense rumble  : dbc - dba > 15  and  (dba >= 85 or dbc >= 85)


-- =============================================================== PART 1: preview (changes nothing)
-- Setup testing to be removed (before Sept 29, Denver time):
select 'noise_logs' as tbl, station_id, count(*) from public.noise_logs    where "timestamp" < timestamptz '2026-09-29 00:00 America/Denver' group by 2
union all
select 'noise_hourly', station_id, count(*)     from public.noise_hourly  where hour_start  < timestamptz '2026-09-29 00:00 America/Denver' group by 2
union all
select 'audio_samples', station_id, count(*)    from public.audio_samples where event_ts    < timestamptz '2026-09-29 00:00 America/Denver' group by 2
order by 1, 2;

-- Events re-checked against today's rule, day by day (Sept 27-28 show here too, but are removed entirely):
select (n."timestamp" at time zone 'America/Denver')::date                                   as denver_day,
       n.station_id,
       count(*)                                                                               as events_now,
       count(*) filter (where n.dba >= 85
                           or (n.dbc - n.dba > 15 and (n.dba >= 85 or n.dbc >= 85)))          as events_after,
       count(*) filter (where n.event_class = 'LF')                                           as rumbles_now,
       count(*) filter (where n.dba < 85 and n.dbc - n.dba > 15 and n.dbc >= 85)              as rumbles_after
from public.noise_logs n
where n.event_class is not null
group by 1, 2
order by 2, 1;


-- =============================================================== PART 2: back up, then apply
begin;

-- Backup: every event row this changes or removes, exactly as it was. Private (no public access).
create table if not exists public.noise_logs_rule_backup as
  select *, now() as backed_up_at from public.noise_logs where false;
alter table public.noise_logs_rule_backup enable row level security;
revoke all on public.noise_logs_rule_backup from anon, authenticated;

insert into public.noise_logs_rule_backup
  select n.*, now() from public.noise_logs n
  where n.event_class is not null
    and (
      -- would no longer be an event at all
      not (n.dba >= 85 or (n.dbc - n.dba > 15 and (n.dba >= 85 or n.dbc >= 85)))
      -- or "very loud + intense rumble" whose difference no longer counts as a rumble
      or (n.event_class = 'A_LF' and n.dba >= 85 and not (n.dbc - n.dba > 15))
    );

-- 0. Setup testing: everything before Sept 29, Denver time, at every station, backed up first.
create table if not exists public.noise_hourly_rule_backup  as select *, now() as backed_up_at from public.noise_hourly  where false;
create table if not exists public.audio_samples_rule_backup as select *, now() as backed_up_at from public.audio_samples where false;
alter table public.noise_hourly_rule_backup  enable row level security;
alter table public.audio_samples_rule_backup enable row level security;
revoke all on public.noise_hourly_rule_backup, public.audio_samples_rule_backup from anon, authenticated;

insert into public.noise_logs_rule_backup
  select n.*, now() from public.noise_logs n
  where n."timestamp" < timestamptz '2026-09-29 00:00 America/Denver'
    and not exists (select 1 from public.noise_logs_rule_backup b                       -- not already backed up above
                    where b.station_id = n.station_id and b."timestamp" = n."timestamp" and b.dba = n.dba and b.dbc = n.dbc);
insert into public.noise_hourly_rule_backup
  select h.*, now() from public.noise_hourly h  where h.hour_start < timestamptz '2026-09-29 00:00 America/Denver';
insert into public.audio_samples_rule_backup
  select a.*, now() from public.audio_samples a where a.event_ts   < timestamptz '2026-09-29 00:00 America/Denver';

delete from public.noise_logs    where "timestamp" < timestamptz '2026-09-29 00:00 America/Denver';
delete from public.noise_hourly  where hour_start  < timestamptz '2026-09-29 00:00 America/Denver';
delete from public.audio_samples where event_ts    < timestamptz '2026-09-29 00:00 America/Denver';

-- 1. Remove events that don't meet today's rule.
delete from public.noise_logs n
where n.event_class is not null
  and not (n.dba >= 85 or (n.dbc - n.dba > 15 and (n.dba >= 85 or n.dbc >= 85)));

-- 2. Very loud events whose dBC - dBA is 15 or less are plain "very loud", not "+ intense rumble".
update public.noise_logs n
set event_class = 'A'
where n.event_class = 'A_LF' and not (n.dbc - n.dba > 15);

-- 3. Keep the hourly summaries' event counts in step with what's left.
update public.noise_hourly h
set events = coalesce((
      select count(*) from public.noise_logs n
      where n.station_id = h.station_id
        and n.event_class is not null and not coalesce(n.is_siren, false)
        and n."timestamp" >= h.hour_start and n."timestamp" < h.hour_start + interval '1 hour'), 0)
where exists (
      select 1 from public.noise_logs_rule_backup b
      where b.station_id = h.station_id
        and b."timestamp" >= h.hour_start and b."timestamp" < h.hour_start + interval '1 hour');

commit;

-- Check: run PART 1 again. events_now should now equal events_after on every day.


-- =============================================================== UNDO (only if needed)
-- The backup holds every changed or removed row as it was. To restore:
--   1. Put back the event_class of the rows that were changed (they still exist):
--        update public.noise_logs n set event_class = b.event_class
--        from public.noise_logs_rule_backup b
--        where n.station_id = b.station_id and n."timestamp" = b."timestamp" and n.dba = b.dba and n.dbc = b.dbc;
--   2. Re-insert the removed rows: ask for help with this step, since it depends on noise_logs' exact columns.
-- Hourly summaries and audio samples from Sept 27-28 are in noise_hourly_rule_backup and audio_samples_rule_backup.
-- When you're sure:  drop table public.noise_logs_rule_backup, public.noise_hourly_rule_backup, public.audio_samples_rule_backup;
