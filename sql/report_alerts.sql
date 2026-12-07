-- 311 REPORT SAFETY + ALERTS
--
-- 1. Two new report statuses, used by the new main.py / denver_311.py:
--      submitting   the Pi is about to click "Submit Case" (saved BEFORE the click)
--      unconfirmed  Submit was clicked but success was not seen, or the Pi died mid-submission. The case may exist:
--                   check before filing again. Never retried automatically.
--    'failed' now always means "nothing was sent" (safe to queue again).
-- 2. Telegram alerts (through your existing send_alert) when a report
--      * failed or is unconfirmed,
--      * has waited over 30 minutes without the Pi picking it up (pending),
--      * has been stuck in processing/submitting for over 30 minutes.
--    Each report is announced once per status, never every 10 minutes.
-- 3. The 10-minute quiet-Pi job (check_alerts_and_ping, from alerts_heartbeat.sql) now runs this check too.
--
-- RUN THIS BEFORE copying the new main.py and denver_311.py to the Pi. Paste the WHOLE file. Safe to run again.
-- Needs quiet_pi_alerts.sql (send_alert) and alerts_heartbeat.sql. The old main.py keeps working after this runs.

-- ===== PART 1: allow the new statuses ======================================================================================
do $do$
declare
  v_type   text;
  v_udt    text;
  c        record;
  v_allowed text[];
begin
  select data_type, udt_name into v_type, v_udt
  from information_schema.columns
  where table_schema = 'public' and table_name = 'pending_reports' and column_name = 'status';
  if v_type is null then
    raise exception 'public.pending_reports has no status column. Nothing was changed.';
  end if;

  if v_type = 'USER-DEFINED' then
    -- status is an enum type: add the two values
    execute format('alter type public.%I add value if not exists %L', v_udt, 'submitting');
    execute format('alter type public.%I add value if not exists %L', v_udt, 'unconfirmed');
    raise notice 'Added submitting and unconfirmed to the enum %', v_udt;
  else
    -- status is text: replace any CHECK constraint that lists the allowed statuses
    for c in
      select con.conname
      from pg_constraint con
      where con.conrelid = 'public.pending_reports'::regclass and con.contype = 'c'
        and pg_get_constraintdef(con.oid) ilike '%status%'
    loop
      execute format('alter table public.pending_reports drop constraint %I', c.conname);
      raise notice 'Dropped the old status check %', c.conname;
    end loop;
    -- the statuses the code uses, plus any other status already present in the table (older versions used other words),
    -- so existing rows are never rejected
    select array_agg(distinct s order by s) into v_allowed
    from (
      select unnest(array['pending', 'processing', 'submitting', 'completed', 'failed', 'rejected', 'unconfirmed']) as s
      union
      select distinct status::text from public.pending_reports where status is not null
    ) x;
    execute format('alter table public.pending_reports add constraint pending_reports_status_check check (status = any (%L::text[]))',
                   v_allowed);
    raise notice 'Status may now be: %', array_to_string(v_allowed, ', ');
  end if;
end
$do$;

-- which status a report was last announced with (so each change is announced once)
alter table public.pending_reports add column if not exists alerted_status text;

-- Do not announce old reports when this is first installed: mark everything older than a day as already seen.
update public.pending_reports
   set alerted_status = status::text
 where alerted_status is null
   and status::text in ('failed', 'unconfirmed', 'pending', 'processing', 'submitting')
   and created_at < now() - interval '1 day';

-- ===== PART 2: the check ===================================================================================================
create or replace function public.check_report_alerts(p_dry_run boolean default false)
returns integer
language plpgsql
set search_path = public
as $fn$
declare
  r       record;
  v_title text;
  v_body  text;
  v_sent  boolean;
  v_n     integer := 0;
begin
  for r in
    select q.* from (
      select p.id, p.station_id, p.status::text as status, p.message, p.created_at, p.alerted_status,
             case when p.status::text in ('failed', 'unconfirmed') then p.status::text
                  else 'stuck_' || p.status::text end as alert_state
      from public.pending_reports p
      where p.created_at >= now() - interval '7 days'
        and (    p.status::text in ('failed', 'unconfirmed')
             or (p.status::text in ('pending', 'processing', 'submitting') and p.created_at < now() - interval '30 minutes'))
    ) q
    where coalesce(q.alerted_status, '') <> q.alert_state
    order by q.created_at
  loop
    v_title := case r.alert_state
                 when 'unconfirmed'       then '311 report UNCONFIRMED: check before filing again'
                 when 'failed'            then '311 report failed (nothing was sent)'
                 when 'stuck_pending'     then '311 report not picked up'
                 when 'stuck_processing'  then '311 report stuck'
                 when 'stuck_submitting'  then '311 report stuck while submitting'
               end;
    v_body := format('Station %s, report %s, queued %s (Denver time).', r.station_id, r.id,
                     to_char(r.created_at at time zone 'America/Denver', 'Mon FMDD, FMHH12:MI AM'))
              || case r.alert_state
                   when 'unconfirmed' then ' Submit Case was clicked but success was not seen. Look for the case on Denver 311 before queuing another report.'
                   when 'failed' then ' Safe to queue again once fixed.'
                   when 'stuck_pending' then ' The Pi has not picked it up for 30+ minutes: is it online?'
                   when 'stuck_processing' then ' The Pi started it 30+ minutes ago and has not finished. Check its log.'
                   when 'stuck_submitting' then ' The Pi was clicking Submit and has not reported back. The case may exist: do not queue another until you have checked.'
                 end
              || case when coalesce(r.message, '') <> '' then ' Pi said: ' || left(r.message, 300) else '' end;
    if p_dry_run then
      raise notice '% - %', v_title, v_body;
      v_n := v_n + 1;
      continue;
    end if;
    v_sent := public.send_alert(v_title, v_body, r.alert_state <> 'failed');
    if v_sent is distinct from false then   -- if the message could not be handed over, try again next time
      update public.pending_reports set alerted_status = r.alert_state where id = r.id;
      v_n := v_n + 1;
    end if;
  end loop;
  return v_n;
end
$fn$;

revoke all on function public.check_report_alerts(boolean) from public, anon, authenticated;

-- ===== PART 3: run it from the 10-minute job (same function as in alerts_heartbeat.sql, now with the report check) ========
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
    if to_regprocedure('public.check_report_alerts(boolean)') is not null then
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
--   select public.check_report_alerts(true);
-- Recent reports and their states:
--   select id, station_id, status, alerted_status, created_at, processed_at, left(message, 80) from public.pending_reports order by created_at desc limit 10;
-- After checking an UNCONFIRMED report on Denver 311 yourself, record what you found, e.g.:
--   update public.pending_reports set status = 'completed', message = 'Checked by hand: case 25-0012345 exists' where id = <id>;
