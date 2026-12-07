-- DATA-FRESHNESS ALERTS (Telegram, through your existing send_alert)
--
-- WHY: the quiet-Pi alert tells you when a meter stops reporting. But several things behind the site can stop on their own
-- while the meter keeps reporting, and the site hides the gap instead of showing an error:
--   * minute summaries      uploaded by each Pi every 5 minutes (burst chart, peak share, rain-by-ear, research data)
--   * hourly summaries      written by the noise-rollup job (heat map coverage)
--   * weather               written by the weather-collect job; if it stops, windy and rainy times stop being set aside
--   * 15-minute rain        written by the weather-collect job (weather_15min.sql)
--   * rain heard            worked out by the weather-collect job from the minute summaries
--   * weather set-asides    refreshed every hour by the weather-aside job (speedup.sql); if it stops, new windy and rainy
--                           times stop being set aside
-- This checks each one in the same 10-minute job and sends "<feed> has stopped updating" when its newest row is older than
-- the limit below, "(still)" reminders every remind_hours (your existing setting), and "<feed> is updating again" once it
-- recovers. Minute summaries are only judged while some meter is checking in (an offline meter is the quiet-Pi alert's job).
-- Feeds whose table isn't installed yet are skipped.
--
-- Paste the WHOLE file. Safe to run again. Needs quiet_pi_alerts.sql (send_alert) and alerts_heartbeat.sql.
-- It also refreshes check_alerts_and_ping so the 10-minute job runs this check alongside the others.

-- ===== PART 1: per-feed state ==============================================================================================
create table if not exists public.data_alert_state (
  feed        text primary key,
  state       text not null default 'ok',     -- 'ok' or 'stale'
  alerted_at  timestamptz
);
alter table public.data_alert_state enable row level security;   -- no policies: private bookkeeping
revoke all on public.data_alert_state from anon, authenticated;

-- ===== PART 2: the check ===================================================================================================
create or replace function public.check_data_alerts(p_dry_run boolean default false)
returns integer
language plpgsql
set search_path = public
as $fn$
declare
  cfg      public.alert_settings%rowtype;
  r        record;
  v_newest timestamptz;
  v_stale  boolean;
  v_old    text;
  v_at     timestamptz;
  v_title  text;
  v_body   text;
  v_sent   boolean;
  v_n      integer := 0;
  v_remind interval;
  v_meter_up boolean;
begin
  select * into cfg from public.alert_settings where id = 1;
  if not found then return 0; end if;
  v_remind := make_interval(hours => greatest(coalesce(cfg.remind_hours, 6), 1));
  v_meter_up := exists (select 1 from public.devices d where d.last_seen >= now() - interval '15 minutes');

  for r in
    select * from (values
      ('minute summaries', 'noise_minute',     'minute_start', interval '30 minutes', true,  'Each Pi uploads them every 5 minutes. Check the Pi''s log for "minute" upload errors, or that research_data.sql is installed.'),
      ('hourly summaries', 'noise_hourly',     'hour_start',   interval '3 hours',    false, 'Written by the noise-rollup job. Check it in Supabase: Integrations > Cron.'),
      ('weather',          'weather_hourly',   'hour_start',   interval '5 hours',    false, 'Written by the weather-collect job. Until it recovers, windy and rainy times are not being set aside.'),
      ('15-minute rain',   'weather_15min',    'slot_start',   interval '5 hours',    false, 'Written by the weather-collect job (weather_15min.sql).'),
      ('rain heard',       'weather_acoustic', 'slot_start',   interval '5 hours',    true,  'Worked out by the weather-collect job from the minute summaries; it stops if they stop.'),
      ('weather set-asides', 'peak_share_cache', 'computed_at', interval '3 hours',    false, 'Refreshed by the weather-aside job (speedup.sql). Until it recovers, new windy and rainy times are not being set aside. Check it in Supabase: Integrations > Cron.')
    ) as x(feed, tbl, col, max_age, needs_meter, hint)
  loop
    continue when to_regclass('public.' || r.tbl) is null;            -- not installed yet
    continue when r.needs_meter and not v_meter_up;                   -- every meter offline: the quiet-Pi alert covers it
    execute format('select max(%I) from public.%I', r.col, r.tbl) into v_newest;
    v_stale := v_newest is null or v_newest < now() - r.max_age;

    select s.state, s.alerted_at into v_old, v_at from public.data_alert_state s where s.feed = r.feed;
    v_old := coalesce(v_old, 'ok');

    continue when (v_stale and v_old = 'stale' and v_at is not null and v_at >= now() - v_remind)   -- already told, no reminder due
               or (not v_stale and v_old = 'ok');                                                      -- all fine

    if v_stale then
      v_title := initcap(left(r.feed, 1)) || substr(r.feed, 2) || ' has stopped updating' || case when v_old = 'stale' then ' (still)' else '' end;
      v_body := coalesce('Newest: ' || to_char(v_newest at time zone 'America/Denver', 'Mon DD HH12:MI AM') || ' Denver time', 'Nothing yet')
                || ' (limit ' || case when extract(epoch from r.max_age) < 3600
                                      then (extract(epoch from r.max_age) / 60)::int || ' min'
                                      else (extract(epoch from r.max_age) / 3600)::int || ' h' end || '). ' || r.hint;
    else
      v_title := initcap(left(r.feed, 1)) || substr(r.feed, 2) || ' is updating again';
      v_body := 'Newest: ' || to_char(v_newest at time zone 'America/Denver', 'Mon DD HH12:MI AM') || ' Denver time.';
    end if;

    if p_dry_run then
      raise notice '% - %', v_title, v_body;
      v_n := v_n + 1;
      continue;
    end if;

    v_sent := public.send_alert(v_title, v_body, false);
    if v_sent is distinct from false then   -- if the message couldn't be handed over, try again next time
      insert into public.data_alert_state as s (feed, state, alerted_at)
      values (r.feed, case when v_stale then 'stale' else 'ok' end, case when v_stale then now() end)
      on conflict (feed) do update set state = excluded.state, alerted_at = excluded.alerted_at;
      v_n := v_n + 1;
    end if;
  end loop;
  return v_n;
end
$fn$;

revoke all on function public.check_data_alerts(boolean) from public, anon, authenticated;

-- ===== PART 3: run it from the 10-minute job ===============================================================================
-- Same function as in alerts_heartbeat.sql / report_alerts.sql / temp_alerts.sql, plus this check. A problem inside the
-- data check is logged and doesn't stop the other alerts or the heartbeat.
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
-- What would be announced right now, without sending anything (expect 0 when everything is fresh):
--   select public.check_data_alerts(true);
-- Each feed's alert state:
--   select * from public.data_alert_state order by feed;
