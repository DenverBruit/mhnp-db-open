-- BACKUP ALERT (Telegram, through your existing send_alert)  (Dec 1 2026)
--
-- WHY: the nightly backup runs on GitHub, and GitHub's scheduler is best effort: runs have started hours late, and one night
-- (Nov 29) the backup failed. The admin page's Backups card shows this, but only if someone opens it. This puts the same
-- check on your phone, next to the other alerts.
--
-- WHAT IT DOES, in the same 10-minute job as the other alerts (it reads backup_status, the row the backup workflow fills in
-- through record_backup(); see admin_health.sql):
--   * "Backup problem" when the last backup attempt FAILED, or when the last GOOD backup is more than 36 hours old (the nightly
--     run is at 09:17 UTC; 36 hours rides out a late or skipped run without waking you, while the admin card goes red at 30).
--   * "(still)" reminders every remind_hours (your existing setting) while it stays that way, and "Backups are back" when the
--     next good backup reports in. Same alert_state table as the other alerts, so mute_alert works on it (key 'backup').
--   * Silent until the first backup has reported in (backup_status has no row before that), so setting it up sets nothing off.
--   * Backups are not tied to a station or a Pi, so nothing here needs a token or a site change.
--
-- RUN: paste the WHOLE file into the Supabase SQL editor. Safe to run again (nothing here sends a message by itself; the
-- 10-minute job does). Needs quiet_pi_alerts.sql (send_alert, alert_state, fmt_age), alerts_heartbeat.sql and admin_health.sql
-- (backup_status). It also refreshes check_alerts_and_ping, the function the 10-minute job runs, so the job runs this check
-- alongside the others. The last alert file you run wins that function: if you ever re-run an OLDER alert file
-- (alerts_heartbeat.sql, report_alerts.sql, temp_alerts.sql, data_alerts.sql), run this file again after it
-- (whats_installed shows backup_alerts.sql as PARTLY until you do). filer_alerts.sql already keeps this hook.

-- ===== PART 1: the check ===================================================================================================
create or replace function public.check_backup_alerts(p_dry_run boolean default false)
returns integer
language plpgsql
set search_path = public
as $fn$
declare
  cfg      public.alert_settings%rowtype;
  b        public.backup_status%rowtype;
  r        record;
  v_stale  constant interval := interval '36 hours';   -- how old the last good backup may be before it counts as a problem
  v_new    text;
  v_action text;
  v_title  text;
  v_body   text;
  v_when   text;
  v_sent   boolean;
  v_store  text;
  v_n      integer := 0;
begin
  select * into cfg from public.alert_settings where id = 1;
  if not found then return 0; end if;
  select * into b from public.backup_status where id = 1;
  if not found then return 0; end if;                                    -- nothing has checked in yet: still being set up

  v_new := case when b.last_ok is true and b.last_ok_at >= now() - v_stale then 'ok' else 'problem' end;
  v_when := case when b.last_ok_at is null then null
                 else to_char(b.last_ok_at at time zone 'America/Denver', 'Mon FMDD, FMHH12:MI AM') end;

  select s.status as old_status, s.since, s.last_notified, coalesce(s.muted, false) as muted, (s.alert_key is not null) as known
    into r
  from (select 1) one
  left join public.alert_state s on s.alert_key = 'backup';

  v_action := case
    when r.muted then 'none'
    when not r.known then case when v_new = 'problem' then 'problem' else 'none' end
    when r.old_status = 'ok' and v_new = 'problem' then 'problem'
    when r.old_status = 'problem' and v_new = 'ok' then 'recovered'
    when r.old_status = 'problem' and v_new = 'problem'
         and (r.last_notified is null
              or r.last_notified < now() - make_interval(hours => greatest(coalesce(cfg.remind_hours, 6), 1))) then 'reminder'
    else 'none'
  end;

  v_sent := false;
  if v_action <> 'none' then
    if v_action = 'recovered' then
      v_title := 'Backups are back';
      v_body  := format('The backup finished %s ago%s.', public.fmt_age(b.last_ok_at),
                        case when b.last_bytes is not null then ' (' || pg_size_pretty(b.last_bytes) || ')' else '' end);
    else
      v_title := case when v_action = 'reminder' then 'Backup is still a problem' else 'Backup problem' end;
      if b.last_ok is false then
        v_body := 'The nightly backup failed' || case when coalesce(b.last_note, '') <> '' then ': ' || b.last_note else '' end || '.'
                  || case when v_when is not null then format(' Last good backup: %s (Denver time), %s ago.', v_when, public.fmt_age(b.last_ok_at))
                          else ' No good backup has been recorded yet.' end
                  || ' Open the run in GitHub (mhnp-backups, Actions) to see why.';
      else
        v_body := format('No good backup has reported in for %s. The nightly run may have been skipped or delayed; you can start it by hand in GitHub (mhnp-backups, Actions, Run workflow). Last good backup: %s (Denver time).',
                         public.fmt_age(b.last_ok_at), coalesce(v_when, 'none recorded'));
      end if;
      if v_action = 'reminder' then
        v_body := v_body || format(' Problem since %s.', to_char(r.since at time zone 'America/Denver', 'Mon FMDD, FMHH12:MI AM'));
      end if;
    end if;

    if p_dry_run then
      raise notice '% - %', v_title, v_body;
      return 1;
    end if;
    v_sent := public.send_alert(v_title, v_body, v_action <> 'recovered');
    if v_sent then v_n := 1; end if;
  end if;

  if p_dry_run then return v_n; end if;
  -- if a message could not be handed over, keep the old status so the same message is tried again next time
  v_store := case when v_action <> 'none' and not v_sent then coalesce(r.old_status, 'ok') else v_new end;
  insert into public.alert_state (alert_key, status, since, last_notified)
  values ('backup', v_store, now(), case when v_sent then now() end)
  on conflict (alert_key) do update
    set status = excluded.status,
        since = case when alert_state.status is distinct from excluded.status then now() else alert_state.since end,
        last_notified = case when v_sent then now() else alert_state.last_notified end;
  return v_n;
end
$fn$;

revoke all on function public.check_backup_alerts(boolean) from public, anon, authenticated;

-- ===== PART 2: run it from the 10-minute job ===============================================================================
-- Same function as in filer_alerts.sql, plus this check. A problem inside the backup check is logged and doesn't stop the
-- other alerts or the heartbeat.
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
    if to_regprocedure('public.check_data_alerts(boolean)') is not null then     -- data-freshness alerts (data_alerts.sql)
      begin
        perform public.check_data_alerts();
      exception when others then
        raise warning 'check_data_alerts failed: %', sqlerrm;
      end;
    end if;
    if to_regprocedure('public.check_filer_alerts(boolean)') is not null then    -- 311 filer offline (filer_alerts.sql)
      begin
        perform public.check_filer_alerts();
      exception when others then
        raise warning 'check_filer_alerts failed: %', sqlerrm;
      end;
    end if;
    if to_regprocedure('public.check_backup_alerts(boolean)') is not null then   -- backup failed or stale (backup_alerts.sql)
      begin
        perform public.check_backup_alerts();
      exception when others then
        raise warning 'check_backup_alerts failed: %', sqlerrm;
      end;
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

-- ===== CHECKS (optional, one at a time, without the leading "--") ========================================================
-- What would be announced right now, without sending anything (0 while the backup is fine or has never checked in):
--   select public.check_backup_alerts(true);
-- The backup's alert state (absent until the first run of the check):
--   select * from public.alert_state where alert_key = 'backup';
-- What the check reads:
--   select * from public.backup_status;
-- Silence it while you work on the backup, and turn it back on:
--   select public.mute_alert('backup', true);
--   select public.mute_alert('backup', false);
