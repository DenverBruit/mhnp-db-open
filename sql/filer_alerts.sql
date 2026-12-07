-- 311 FILER OFFLINE ALERT (Telegram, through your existing send_alert)  (Nov 2026)
--
-- WHY: the quiet-Pi alert watches stations, and the 311 filer Pi (mhnp-311, report_filer.sql) has no station, so if it died
-- nothing would tell you. The only other sign would be a reader's report waiting 30+ minutes ("311 report not picked up"),
-- which can be days later because reports are rare, and that reader's report is the one left waiting.
--
-- WHAT IT DOES, in the same 10-minute job as the other alerts:
--   * "311 filer is offline" when the filer Pi hasn't checked in (devices.last_seen) for 30 minutes. The meters' window is
--     shorter; 30 minutes rides out a home internet blip or a router restart without a message.
--   * "(still)" reminders every remind_hours (your existing setting) while it stays offline, and "311 filer is back" when it
--     checks in again. Same alert_state table as the quiet-Pi alert, so mute_alert works on it too (key 'filer:<serial>').
--   * Silent until the filer has checked in at least once on its current token: issuing the token and setting the Pi up
--     doesn't set it off, and a Pi whose token was revoked (revoke_device_token) is no longer watched.
-- The filer sends its check-in every 5 minutes (main.py's device thread, same as a meter), so the Pi needs no change.
-- Overheating is already covered: temp_alerts.sql watches every Pi that checks in, the filer included.
--
-- RUN: paste the WHOLE file into the Supabase SQL editor. Safe to run again. Needs quiet_pi_alerts.sql (send_alert,
-- alert_state), alerts_heartbeat.sql and report_filer.sql. It also refreshes check_alerts_and_ping (as data_alerts.sql
-- does) so the 10-minute job runs this check alongside the others; if you ever re-run an older alert file
-- (alerts_heartbeat.sql, report_alerts.sql, temp_alerts.sql, data_alerts.sql), run this file again after it
-- (whats_installed shows filer_alerts.sql as PARTLY until you do).

-- ===== PART 1: the check ===================================================================================================
create or replace function public.check_filer_alerts(p_dry_run boolean default false)
returns integer
language plpgsql
set search_path = public
as $fn$
declare
  cfg      public.alert_settings%rowtype;
  r        record;
  v_quiet  constant interval := interval '30 minutes';   -- how long without a check-in before the filer counts as offline
  v_title  text;
  v_body   text;
  v_sent   boolean;
  v_store  text;
  v_n      integer := 0;
begin
  select * into cfg from public.alert_settings where id = 1;
  if not found then return 0; end if;

  for r in
    with filers as (
      select 'filer:' || d.hardware_serial as alert_key, d.last_seen,
             case when d.last_seen >= now() - v_quiet then 'ok' else 'problem' end as new_status
      from public.devices d
      where d.role = 'filer'
        and d.token_hash is not null                                      -- revoked: no longer watched
        and d.last_seen is not null                                       -- never checked in yet: still being set up
        -- not since this token was issued: same. Strictly later: issue_device_token stamps last_seen with the issue time itself,
        -- which is not a check-in from the Pi (Nov 23: that stamp set off a false "offline" 30 minutes after issuing the token).
        and (d.token_issued_at is null or d.last_seen > d.token_issued_at)
    )
    select f.alert_key, f.last_seen, f.new_status,
           s.status as old_status, s.since,
           case
             when coalesce(s.muted, false) then 'none'
             when s.alert_key is null then case when f.new_status = 'problem' then 'problem' else 'none' end
             when s.status = 'ok' and f.new_status = 'problem' then 'problem'
             when s.status = 'problem' and f.new_status = 'ok' then 'recovered'
             when s.status = 'problem' and f.new_status = 'problem'
                  and (s.last_notified is null
                       or s.last_notified < now() - make_interval(hours => greatest(coalesce(cfg.remind_hours, 6), 1))) then 'reminder'
             else 'none'
           end as action,
           (select count(*) from public.pending_reports p where p.status::text = 'pending') as waiting
    from filers f
    left join public.alert_state s on s.alert_key = f.alert_key
    order by f.alert_key
  loop
    v_sent := false;
    if r.action <> 'none' then
      if r.action = 'recovered' then
        v_title := '311 filer is back';
        v_body  := 'The 311 filer Pi is checking in again.'
                   || case when r.waiting > 0 then format(' %s queued report(s) will go out now.', r.waiting) else '' end;
      else
        v_title := case when r.action = 'reminder' then '311 filer is still offline' else '311 filer is offline' end;
        v_body  := format('The 311 filer Pi (mhnp-311) hasn''t checked in for %s, so readers'' 311 reports wait in the queue until it''s back. Check its power and network, then Raspberry Pi Connect. Last check-in: %s (Denver time).',
                          public.fmt_age(r.last_seen),
                          to_char(r.last_seen at time zone 'America/Denver', 'Mon FMDD, FMHH12:MI AM'))
                   || case when r.waiting > 0 then format(' %s report(s) waiting.', r.waiting) else '' end
                   || case when r.action = 'reminder'
                           then format(' Offline since %s.', to_char(r.since at time zone 'America/Denver', 'Mon FMDD, FMHH12:MI AM'))
                           else '' end;
      end if;

      if p_dry_run then
        raise notice '% - %', v_title, v_body;
        v_n := v_n + 1;
        continue;
      end if;
      v_sent := public.send_alert(v_title, v_body, r.action <> 'recovered');
      if v_sent then v_n := v_n + 1; end if;
    end if;

    continue when p_dry_run;
    -- if a message could not be handed over, keep the old status so the same message is tried again next time
    v_store := case when r.action <> 'none' and not v_sent then coalesce(r.old_status, 'ok') else r.new_status end;
    insert into public.alert_state (alert_key, status, since, last_notified)
    values (r.alert_key, v_store, now(), case when v_sent then now() end)
    on conflict (alert_key) do update
      set status = excluded.status,
          since = case when alert_state.status is distinct from excluded.status then now() else alert_state.since end,
          last_notified = case when v_sent then now() else alert_state.last_notified end;
  end loop;
  return v_n;
end
$fn$;

revoke all on function public.check_filer_alerts(boolean) from public, anon, authenticated;

-- ===== PART 2: run it from the 10-minute job ===============================================================================
-- Same function as in data_alerts.sql, plus this check. A problem inside the filer check is logged and doesn't stop the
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
-- What would be announced right now, without sending anything (0 until the filer has checked in, then 0 while it's fine):
--   select public.check_filer_alerts(true);
-- The filer's alert state (absent until its first check-in):
--   select * from public.alert_state where alert_key like 'filer:%';
-- Silence it while you work on the Pi (same as for a meter), and turn it back on:
--   select public.mute_alert('filer:PASTE-THE-SERIAL', true);
--   select public.mute_alert('filer:PASTE-THE-SERIAL', false);
