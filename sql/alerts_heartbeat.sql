-- ALERTS HEARTBEAT ("dead man's switch") for the quiet-Pi alerts.
--
-- The Telegram alerts run INSIDE Supabase (pg_cron every 10 minutes, quiet_pi_alerts.sql). If that job stops (pg_cron off, the
-- function erroring, the project paused or down), the alerts go silent, which looks exactly like "all good". This makes the job
-- check in with an outside service (healthchecks.io, free) every time it finishes. If the check-ins stop, THAT service tells you,
-- by email and/or Telegram, independently of Supabase. If the check itself fails, it reports the error straight away.
--
-- Needs quiet_pi_alerts.sql and quiet_pi_alerts_schedule.sql to have been run already. Safe to run again.
-- Paste PART 1 whole. Then do the STEPS one at a time.

-- ===== PART 1: the setting, and a wrapper the schedule runs instead of check_alerts() ======================================
alter table public.alert_settings add column if not exists heartbeat_url text;

create or replace function public.check_alerts_and_ping()
returns void
language plpgsql
set search_path = public
as $fn$
declare
  v_url text;
begin
  select heartbeat_url into v_url from public.alert_settings where id = 1;
  begin
    perform * from public.check_alerts();
    if to_regprocedure('public.check_report_alerts(boolean)') is not null then   -- 311 report alerts (report_alerts.sql)
      perform public.check_report_alerts();
    end if;
    if to_regprocedure('public.check_temp_alerts(boolean)') is not null then     -- hot-meter alerts (temp_alerts.sql)
      perform public.check_temp_alerts();
    end if;
  exception when others then
    -- the check failed: report it at once (healthchecks.io's /fail address), then stop without the normal check-in
    if coalesce(v_url, '') <> '' then
      perform net.http_post(url := v_url || '/fail', body := jsonb_build_object('error', left(sqlerrm, 500)));
    end if;
    raise warning 'check_alerts failed: %', sqlerrm;
    return;
  end;
  if coalesce(v_url, '') <> '' then
    perform net.http_get(url := v_url);   -- "the check ran and finished"
  end if;
end
$fn$;

revoke all on function public.check_alerts_and_ping() from public, anon, authenticated;

-- ===== STEPS: one at a time, copy each statement WITHOUT the leading "--" ================================================
-- Step 1: at https://healthchecks.io sign up (free), then "Add Check":
--           Name: Mile High quiet-Pi alerts    Schedule: Period 10 minutes, Grace 15 minutes
--         Under Integrations add Email (on by default) and, if you like, Telegram (it walks you through it in the Telegram app).
--         Copy the check's ping URL, which looks like https://hc-ping.com/1234abcd-....
-- Step 2: store it:
--   update public.alert_settings set heartbeat_url = 'https://hc-ping.com/PASTE-YOUR-UUID' where id = 1;
-- Step 3: try it by hand (the check on healthchecks.io should turn green within a minute):
--   select public.check_alerts_and_ping();
-- Step 4: make the 10-minute schedule use it (this REPLACES the existing quiet-pi-alerts job, same name, same timing):
--   select cron.schedule('quiet-pi-alerts', '*/10 * * * *', 'select public.check_alerts_and_ping()');
-- Step 5: confirm:
--   select jobname, schedule, command, active from cron.job where jobname = 'quiet-pi-alerts';
--
-- To go back: select cron.schedule('quiet-pi-alerts', '*/10 * * * *', 'select public.check_alerts()');
