-- LIVE CHECK for filer_alerts.sql, run against the real database and ALWAYS rolled back.
-- Paste the whole file into the Supabase SQL editor (after filer_alerts.sql is installed). It replaces send_alert with a stub
-- that records messages instead of sending them, walks a made-up filer Pi (TESTFILER0000) through every case, then ends with an
-- error on purpose: "ROLLBACK-TEST-RESULTS: ..." is the result, and the error undoes everything (stub, test Pi, alert state).
-- Expected (Nov 9 2026, remind_hours = 24): 1 sent=0 none, 1b sent=0 none (added Nov 23), 2 sent=0 ok, 3 would=1 ok logged=0, 4 sent=1 problem, 5 sent=0,
-- 6 sent=0 (7 h < 24 h reminder), 7 sent=1 ok, 8-11 sent=0, 12 filer msgs=1.
-- Afterwards, to confirm nothing stayed:  select prosrc like '%sent_log%' from pg_proc where proname = 'send_alert';  -> false

create temp table sent_log (seq serial, title text, body text, urgent boolean);
create or replace function public.send_alert(p_title text, p_message text, p_urgent boolean default false)
returns boolean language plpgsql set search_path = public as $s$
begin insert into sent_log (title, body, urgent) values (p_title, p_message, p_urgent); return true; end $s$;

do $t$
declare out text := ''; k text := 'filer:TESTFILER0000'; n int; st text;
begin
  insert into public.devices (hardware_serial, station_id, token_hash, token_issued_at, role, last_seen)
  values ('TESTFILER0000', null, 'x', now() - interval '2 hours', 'filer', null);

  n := public.check_filer_alerts(); out := out || E'\n1 never seen: sent=' || n || ' state=' || coalesce((select status from alert_state where alert_key=k),'none');
  update devices set last_seen = token_issued_at where hardware_serial='TESTFILER0000';  -- the stamp issue_device_token leaves
  n := public.check_filer_alerts(); out := out || E'\n1b only the issue-time stamp: sent=' || n || ' state=' || coalesce((select status from alert_state where alert_key=k),'none');
  update devices set last_seen = now() - interval '10 minutes' where hardware_serial='TESTFILER0000';
  n := public.check_filer_alerts(); out := out || E'\n2 fresh: sent=' || n || ' state=' || coalesce((select status from alert_state where alert_key=k),'none');
  update devices set last_seen = now() - interval '45 minutes' where hardware_serial='TESTFILER0000';
  n := public.check_filer_alerts(true); out := out || E'\n3 dry run offline: would=' || n || ' state=' || (select status from alert_state where alert_key=k) || ' logged=' || (select count(*) from sent_log);
  n := public.check_filer_alerts(); out := out || E'\n4 offline: sent=' || n || ' state=' || (select status from alert_state where alert_key=k);
  n := public.check_filer_alerts(); out := out || E'\n5 again: sent=' || n;
  update alert_state set last_notified = now() - interval '7 hours' where alert_key=k;
  n := public.check_filer_alerts(); out := out || E'\n6 reminder due: sent=' || n;
  update devices set last_seen = now() where hardware_serial='TESTFILER0000';
  n := public.check_filer_alerts(); out := out || E'\n7 back: sent=' || n || ' state=' || (select status from alert_state where alert_key=k);
  n := public.check_filer_alerts(); out := out || E'\n8 again: sent=' || n;
  update devices set last_seen = now() - interval '3 hours' where hardware_serial='TESTFILER0000';  -- older than token
  n := public.check_filer_alerts(); out := out || E'\n9 seen only before token: sent=' || n;
  update devices set last_seen = now() - interval '1 hour', token_hash = null where hardware_serial='TESTFILER0000';
  n := public.check_filer_alerts(); out := out || E'\n10 revoked: sent=' || n;
  update devices set token_hash = 'x' where hardware_serial='TESTFILER0000';
  perform public.mute_alert(k, true);
  n := public.check_filer_alerts(); out := out || E'\n11 muted+offline: sent=' || n;
  out := out || E'\nMESSAGES:';
  select out || string_agg(E'\n  [' || case when urgent then 'urgent' else 'quiet' end || '] ' || title || ' | ' || body, '' order by seq) into out from sent_log where title like '311 filer%';
  perform public.mute_alert(k, false); delete from alert_state where alert_key = k;
  delete from sent_log;
  perform public.check_alerts_and_ping();
  out := out || E'\n12 via 10-min job: filer msgs=' || (select count(*) from sent_log where title like '311 filer%');
  raise exception 'ROLLBACK-TEST-RESULTS:%', out;
end $t$;
