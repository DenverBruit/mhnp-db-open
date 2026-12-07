-- SCHEDULED JOBS: every pg_cron job the project runs, in one place.
--
-- WHAT THIS IS FOR: pg_cron jobs are NOT in the nightly backup (they live in the `cron` schema, which a restore does not
-- load), so after restoring into a new Supabase project they are gone. Paste this file to put all of them back at once.
-- The same jobs are also scheduled by the file that owns each one (named in the comments below); this file is the single
-- copy to keep in step with the live database.
--
-- WHAT TO RUN, AND IN WHAT ORDER (after a restore into a new project):
--   1. Database > Extensions: turn on pg_cron and pg_net (BEFORE restoring; the restore needs them).
--   2. Restore the backup (README in the mhnp-backups repo).
--   3. Paste THIS file into the Supabase SQL editor and press Run.
--   4. Paste whats_installed.sql, then run:  select * from public.whats_installed();   Section "2 Scheduled jobs" should say OK.
--
-- SAFE TO RE-RUN: cron.schedule() with an existing job name replaces that job's schedule and command; it never adds a copy.
-- Each job calls a function that the other SQL files create, so those files (or a restore) must be in place first.
-- Times are UTC (pg_cron's clock). Denver is 7 hours behind in winter, 6 in summer.
--
-- TO ADD A JOB: add its line here AND to the list in PART 2 of whats_installed.sql (sql/test_scheduled_jobs.py fails if the
-- two differ). Checked against the live database on Dec 1 2026: these were exactly what was running
-- (monthly-stats came later, Dec 3 2026; night-baseline, Dec 6 2026).

-- noise_logs_retention.sql: summarize each hour into noise_hourly (minute 7 of every hour)
select cron.schedule('noise-rollup', '7 * * * *', 'select public.rollup_noise_hourly()');

-- noise_logs_retention.sql: delete routine readings older than 72 hours (09:15 UTC daily)
select cron.schedule('noise-prune', '15 9 * * *', 'select public.prune_noise_logs(72)');

-- alerts_heartbeat.sql: Telegram alert when a monitor goes quiet, and ping the heartbeat (every 10 minutes)
select cron.schedule('quiet-pi-alerts', '*/10 * * * *', 'select public.check_alerts_and_ping()');

-- new_contact_alert.sql: Telegram alert for a new contact-form message (every 5 minutes)
select cron.schedule('new-contact-alert', '*/5 * * * *', 'select public.check_new_contacts()');

-- host_agreements.sql: Telegram alert for a new host sign-up (every 5 minutes)
select cron.schedule('new-host-alert', '*/5 * * * *', 'select public.check_new_hosts()');

-- weather_flags.sql: fetch hourly wind and rain for each monitor (minute 7 of every hour)
select cron.schedule('weather-collect', '7 * * * *', 'select public.weather_collect()');

-- speedup.sql: remember which 15-minute slots are set aside for weather; refresh peak share (minute 12 of every hour)
select cron.schedule('weather-aside', '12 * * * *', 'select public.speedup_refresh()');

-- burst_cache.sql: the Noise at Night charts' hourly numbers (minute 17 of every hour)
select cron.schedule('burst-cache', '17 * * * *', 'select public.burst_cache_refresh()');

-- summary_cache.sql: the site-wide 14-day totals and rumble comparison, ready ahead of time (minutes 4, 14, 24 ... of every hour)
select cron.schedule('summary-cache', '4-59/10 * * * *', 'select public.summary_cache_refresh()');

-- noise_daily.sql: add up each day for the meter panel's long-term view (minute 27 of every hour)
select cron.schedule('noise-daily', '27 * * * *', 'select public.refresh_noise_daily(2)');

-- admin_health.sql: record the database's size once a day (09:43 UTC)
select cron.schedule('db-snapshot', '43 9 * * *', 'select public.take_db_snapshot()');

-- monthly_stats.sql: last month's figures for Key Findings, daily in the first week of a month (10:41 UTC)
select cron.schedule('monthly-stats', '41 10 1-7 * *', 'select public.refresh_monthly_stats()');

-- night_baseline.sql: record each monitor's quiet 1-4 AM level and alert if it has shifted (12:53 UTC daily, after the window closes)
select cron.schedule('night-baseline', '53 12 * * *', 'select public.night_baseline_daily()');

-- Check: this should list the 13 jobs above, all active.
select jobname, schedule, command, active from cron.job order by jobname;
