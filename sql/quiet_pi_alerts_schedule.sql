-- QUIET-PI ALERTS: the 10-minute schedule.
--
-- RECOVERED FILE (Nov 14 2026). The original was run in Supabase in October and never saved. This rebuilds it from the job
-- that is installed (name quiet-pi-alerts, every 10 minutes).
--
-- RUN: after quiet_pi_alerts.sql. Safe to run again: it schedules the job only when no job with this name exists, so
-- re-running it never changes a job that is already there. (That matters: alerts_heartbeat.sql step 4 changes this job to
-- run check_alerts_and_ping(), which also runs the report, temperature, data and 311-filer alerts. Putting the plain
-- check_alerts() back would quietly switch all of those off.)
--
-- REBUILDING A PROJECT FROM SCRATCH: run this, then alerts_heartbeat.sql and do its step 4, which replaces the job's command.
-- Needs the pg_cron and pg_net extensions (Supabase dashboard > Database > Extensions).

select cron.schedule('quiet-pi-alerts', '*/10 * * * *', 'select public.check_alerts()')
where not exists (select 1 from cron.job where jobname = 'quiet-pi-alerts');

-- check it:
--   select jobname, schedule, command, active from cron.job where jobname = 'quiet-pi-alerts';
-- stop it (the alerts go silent): select cron.unschedule('quiet-pi-alerts');
