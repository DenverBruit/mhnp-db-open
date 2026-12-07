-- HOT-METER ALERTS (Telegram, through your existing send_alert)
--
-- Every Pi reports its hottest CPU temperature since the last report (devices.cpu_temp_max_c) and whether it is slowing
-- itself down right now (devices.throttled_now), every 5 minutes. This checks them in the same 10-minute job as the
-- quiet-Pi and 311 alerts, and tells you:
--   * "Meter is running hot"      when a meter reaches temp_warn_c (default 75 C);
--   * "Meter is overheating"      when it reaches temp_crit_c (default 82 C) or is throttling right now;
--   * "Meter has cooled down"     once it is back below temp_warn_c - 5 (so it doesn't flap around the limit).
-- Each change is announced once. If a meter stays hot, you get a reminder every remind_hours (your existing setting).
-- Only meters that reported in the last 15 minutes are judged (an offline meter is the quiet-Pi alert's job).
--
-- Paste the WHOLE file. Safe to run again. Needs quiet_pi_alerts.sql (send_alert) and alerts_heartbeat.sql.
-- It also refreshes check_alerts_and_ping so the 10-minute job runs this check (and the 311 report check, if installed).

-- ===== PART 1: settings and per-meter state ================================================================================
alter table public.alert_settings add column if not exists temp_warn_c real not null default 75;
alter table public.alert_settings add column if not exists temp_crit_c real not null default 82;
alter table public.devices add column if not exists temp_alert_state text;          -- null/'ok', 'hot', 'critical'
alter table public.devices add column if not exists temp_alerted_at timestamptz;

-- ===== PART 2: the check ===================================================================================================
create or replace function public.check_temp_alerts(p_dry_run boolean default false)
returns integer
language plpgsql
set search_path = public
as $fn$
declare
  cfg     public.alert_settings%rowtype;
  r       record;
  v_new   text;
  v_title text;
  v_body  text;
  v_sent  boolean;
  v_n     integer := 0;
  v_remind interval;
begin
  select * into cfg from public.alert_settings where id = 1;
  if not found then return 0; end if;
  v_remind := make_interval(hours => greatest(coalesce(cfg.remind_hours, 6), 1));

  for r in
    select d.hardware_serial, d.station_id, d.cpu_temp_c, d.cpu_temp_max_c, d.throttled_now, d.throttled,
           coalesce(d.temp_alert_state, 'ok') as old_state, d.temp_alerted_at,
           coalesce(s.name, d.station_id, d.hardware_serial) as label
    from public.devices d
    left join public.stations s on s.id = d.station_id
    where d.last_seen >= now() - interval '15 minutes'
      and d.cpu_temp_max_c is not null
  loop
    -- the new state, with 5 degrees of hysteresis on the way down
    v_new := case
               when r.cpu_temp_max_c >= cfg.temp_crit_c or coalesce(r.throttled_now, false) then 'critical'
               when r.cpu_temp_max_c >= cfg.temp_warn_c then 'hot'
               when r.old_state in ('hot', 'critical') and r.cpu_temp_max_c >= cfg.temp_warn_c - 5 then 'hot'
               else 'ok'
             end;

    continue when v_new = r.old_state
              and not (v_new <> 'ok' and (r.temp_alerted_at is null or r.temp_alerted_at < now() - v_remind));
    -- a critical meter easing to merely hot is not news (wait for it to cool properly), unless a reminder is due
    if r.old_state = 'critical' and v_new = 'hot'
       and r.temp_alerted_at is not null and r.temp_alerted_at >= now() - v_remind then
      continue;
    end if;

    v_title := case v_new
                 when 'critical' then r.label || ' is overheating'
                 when 'hot'      then r.label || ' is running hot'
                 else r.label || ' has cooled down'
               end
               || case when v_new <> 'ok' and r.old_state <> 'ok' and v_new <> 'critical' or (v_new = r.old_state and v_new <> 'ok')
                       then ' (still)' else '' end;
    v_body := format('Hottest CPU reading in the last 5 minutes: %s C (now %s C).',
                     round(r.cpu_temp_max_c::numeric, 1), coalesce(round(r.cpu_temp_c::numeric, 1)::text, '?'))
              || case v_new
                   when 'critical' then case when coalesce(r.throttled_now, false)
                                             then ' The Pi is slowing itself down right now, so readings may lag.'
                                             else '' end
                                        || ' Check the box is shaded and vented and the fan is running.'
                   when 'hot' then format(' Warning level is %s C; the Pi throttles hard near 80-85 C. Shade and ventilation help most.', cfg.temp_warn_c)
                   else ' Back to normal.'
                 end;

    if p_dry_run then
      raise notice '% - %', v_title, v_body;
      v_n := v_n + 1;
      continue;
    end if;

    v_sent := public.send_alert(v_title, v_body, v_new = 'critical');
    if v_sent is distinct from false then   -- if the message couldn't be handed over, try again next time
      update public.devices
         set temp_alert_state = v_new, temp_alerted_at = case when v_new = 'ok' then null else now() end
       where hardware_serial = r.hardware_serial;
      v_n := v_n + 1;
    end if;
  end loop;
  return v_n;
end
$fn$;

revoke all on function public.check_temp_alerts(boolean) from public, anon, authenticated;

-- ===== PART 3: run it from the 10-minute job ===============================================================================
-- Same function as in alerts_heartbeat.sql / report_alerts.sql; each optional check runs only if it is installed.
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

-- ===== CHECKS (optional, one at a time, without the leading "--") ========================================================
-- What would be announced right now, without sending anything:
--   select public.check_temp_alerts(true);
-- Each meter's latest temperatures:
--   select station_id, last_seen, cpu_temp_c, cpu_temp_max_c, throttled_now, temp_alert_state from public.devices order by station_id;
-- Change the limits (e.g. warn at 70, critical at 80):
--   update public.alert_settings set temp_warn_c = 70, temp_crit_c = 80 where id = 1;
