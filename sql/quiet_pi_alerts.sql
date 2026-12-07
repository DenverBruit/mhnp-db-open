-- QUIET-PI ALERTS: the phone alerts when a meter goes quiet, and the sender the other alert files use.
--
-- RECOVERED FILE (Nov 14 2026). The original of this file was run in Supabase in October and never saved. This version was
-- rebuilt from what is installed in the database (every function body below is the installed one, line for line), plus the
-- table definitions, so a fresh project can be rebuilt from this repo. The wording of the comments is new.
--
-- WHAT IT INSTALLS
--   alert_settings   one row: where alerts go (Telegram, ntfy, Discord or Slack) and how quiet is "quiet"
--   alert_state      what each watched thing (each station, the database size) looked like last time, and whether it is muted
--   fmt_age, send_alert, check_alerts, mute_alert
--
-- RUN: paste the WHOLE file into the Supabase SQL editor. Safe to run again (nothing here sends a message or schedules a job).
-- ORDER: this file, then quiet_pi_alerts_schedule.sql (the 10-minute job), then alerts_heartbeat.sql (the outside check-in),
--        then new_contact_alert.sql, report_alerts.sql, temp_alerts.sql, data_alerts.sql, filer_alerts.sql, host_agreements.sql.
--
-- The alert settings (bot token, chat id) are DATA in alert_settings, never in this file. Do not paste them into a file here.
-- These two tables have row level security on, no policies and no API grants on purpose: only Supabase itself reads them,
-- so there is no grant_api_access step for them.

-- ===== PART 1: the two tables ===============================================================================================
create table if not exists public.alert_settings (
  id             integer primary key default 1 check (id = 1),
  enabled        boolean not null default true,
  kind           text    not null default 'ntfy' check (kind in ('ntfy', 'discord', 'slack', 'telegram')),
  url            text    not null default 'https://ntfy.sh',
  topic          text,
  quiet_minutes  integer not null default 20 check (quiet_minutes >= 0),
  remind_hours   integer not null default 24 check (remind_hours >= 1),
  db_limit_mb    integer not null default 400 check (db_limit_mb >= 50)
);

create table if not exists public.alert_state (
  alert_key      text primary key,
  status         text not null check (status in ('ok', 'problem')),
  since          timestamptz not null default now(),
  last_notified  timestamptz,
  muted          boolean not null default false
);

-- columns added after the first version (safe to repeat)
alter table public.alert_settings add column if not exists token text;
alter table public.alert_settings add column if not exists last_error text;
alter table public.alert_settings add column if not exists last_error_at timestamptz;

-- the list of channels grew (slack, telegram): make an older table accept them
alter table public.alert_settings drop constraint if exists alert_settings_kind_check;
alter table public.alert_settings add constraint alert_settings_kind_check check (kind in ('ntfy', 'discord', 'slack', 'telegram'));

alter table public.alert_settings enable row level security;
alter table public.alert_state enable row level security;
revoke all on table public.alert_settings from public, anon, authenticated;
revoke all on table public.alert_state from public, anon, authenticated;

insert into public.alert_settings (id) values (1) on conflict (id) do nothing;

-- ===== PART 2: the functions ================================================================================================
-- "12 minutes", "3 hours", "2 days": how long ago something was
create or replace function public.fmt_age(p_since timestamptz)
returns text
language sql stable
set search_path = public
as $fn$
  select case
    when p_since is null then 'a long time'
    when now() - p_since < interval '90 minutes' then greatest(round(extract(epoch from now() - p_since) / 60), 1)::int || ' minutes'
    when now() - p_since < interval '48 hours' then round(extract(epoch from now() - p_since) / 3600)::int || ' hours'
    else round(extract(epoch from now() - p_since) / 86400)::int || ' days'
  end
$fn$;

-- hands one message to the chosen channel; returns true when it was handed over, false (and the reason in
-- alert_settings.last_error) when not
create or replace function public.send_alert(p_title text, p_message text, p_urgent boolean default false)
returns boolean
language plpgsql
set search_path = public
as $fn$
declare
  cfg  public.alert_settings%rowtype;
  hdrs jsonb;
begin
  select * into cfg from public.alert_settings where id = 1;
  if not found or not cfg.enabled then
    return false;
  end if;
  if cfg.kind = 'ntfy' then
    if cfg.topic is null or cfg.topic = '' then
      raise exception 'ntfy needs a topic: see alert_settings.topic';
    end if;
    hdrs := jsonb_build_object('Content-Type', 'application/json');
    if cfg.token is not null and cfg.token <> '' then
      hdrs := hdrs || jsonb_build_object('Authorization', 'Bearer ' || cfg.token);
    end if;
    perform net.http_post(
      url     := cfg.url,
      headers := hdrs,
      body    := jsonb_build_object(
                   'topic', cfg.topic, 'title', p_title, 'message', p_message,
                   'priority', case when p_urgent then 4 else 3 end,
                   'tags', case when p_urgent then jsonb_build_array('rotating_light') else jsonb_build_array('white_check_mark') end));
  elsif cfg.kind = 'telegram' then
    if cfg.token is null or cfg.token = '' or cfg.topic is null or cfg.topic = '' then
      raise exception 'telegram needs a bot token (alert_settings.token) and a chat id (alert_settings.topic)';
    end if;
    perform net.http_post(
      url  := 'https://api.telegram.org/bot' || cfg.token || '/sendMessage',
      body := jsonb_build_object('chat_id', cfg.topic, 'text', p_title || E'\n' || p_message, 'disable_notification', not p_urgent));
  elsif cfg.kind = 'discord' then
    perform net.http_post(url := cfg.url, body := jsonb_build_object('content', '**' || p_title || '**' || E'\n' || p_message));
  else
    perform net.http_post(url := cfg.url, body := jsonb_build_object('text', '*' || p_title || '*' || E'\n' || p_message));
  end if;
  update public.alert_settings set last_error = null, last_error_at = null where id = 1 and last_error is not null;
  return true;
exception when others then
  raise warning 'send_alert failed: %', sqlerrm;
  update public.alert_settings set last_error = left(sqlerrm, 500), last_error_at = now() where id = 1;
  return false;
end
$fn$;

-- looks at every active station (and the database size), decides what changed since last time, sends the messages.
-- check_alerts(true) is a dry run: it returns what it would say and sends and saves nothing.
create or replace function public.check_alerts(p_dry_run boolean default false)
returns table(r_key text, r_status text, r_action text, r_message text)
language plpgsql
set search_path = public
as $fn$
declare
  cfg      public.alert_settings%rowtype;
  r        record;
  v_title  text;
  v_body   text;
  v_when   text;
  v_urgent boolean;
  v_sent   boolean;
  v_store  text;
begin
  select * into cfg from public.alert_settings where id = 1;
  if not found then
    raise exception 'alert_settings is empty: run quiet_pi_alerts.sql again';
  end if;

  for r in
    with watched as (
      select 'station:' || s.id as alert_key,
             coalesce(s.name, s.id) as label,
             (select max(n."timestamp") from public.noise_logs n where n.station_id = s.id) as last_reading,
             (select max(d.last_seen) from public.devices d where d.station_id = s.id) as last_checkin
      from public.stations s
      where s.is_active is true
        and exists (select 1 from public.devices d where d.station_id = s.id)
    ),
    judged as (
      select alert_key, label, last_reading, last_checkin,
             case when last_reading is not null and last_reading >= now() - make_interval(mins => cfg.quiet_minutes)
                  then 'ok' else 'problem' end as new_status,
             case when last_checkin is not null and last_checkin >= now() - make_interval(mins => cfg.quiet_minutes)
                  then 'sensor' else 'offline' end as cause
      from watched
      union all
      select 'database_size', 'Database', null, null,
             case when pg_database_size(current_database()) > cfg.db_limit_mb::bigint * 1048576 then 'problem' else 'ok' end,
             'size'
    )
    select j.alert_key, j.label, j.last_reading, j.last_checkin, j.new_status, j.cause,
           s.status as old_status, s.since as since, coalesce(s.muted, false) as muted,
           case
             when coalesce(s.muted, false) then 'none'
             when s.alert_key is null then case when j.new_status = 'problem' then 'problem' else 'none' end
             when s.status = 'ok' and j.new_status = 'problem' then 'problem'
             when s.status = 'problem' and j.new_status = 'ok' then 'recovered'
             when s.status = 'problem' and j.new_status = 'problem'
                  and (s.last_notified is null or s.last_notified < now() - make_interval(hours => cfg.remind_hours)) then 'reminder'
             else 'none'
           end as action
    from judged j
    left join public.alert_state s on s.alert_key = j.alert_key
    order by j.alert_key
  loop
    v_title := null; v_body := null; v_urgent := false; v_sent := false;

    if r.action <> 'none' then
      v_when := case when r.last_reading is null then 'No reading has ever arrived.'
                     else format('Last reading: %s (Denver time).', to_char(r.last_reading at time zone 'America/Denver', 'Mon FMDD, FMHH12:MI AM')) end;
      if r.alert_key = 'database_size' then
        if r.action = 'recovered' then
          v_title := 'Database is back under its limit';
          v_body  := format('Now %s MB (alert level %s MB).', round(pg_database_size(current_database()) / 1048576.0), cfg.db_limit_mb);
        else
          v_title  := 'Database is getting full';
          v_urgent := true;
          v_body   := format('%s MB used (alert level %s MB, free-tier limit 500 MB). Check that the retention jobs are running: select jobname, active from cron.job;',
                             round(pg_database_size(current_database()) / 1048576.0), cfg.db_limit_mb);
        end if;
      elsif r.action = 'recovered' then
        v_title := r.label || ' is back';
        v_body  := 'Readings are arriving again.';
      else
        v_title  := case when r.action = 'reminder' then r.label || ' is still quiet' else r.label || ' is quiet' end;
        v_urgent := true;
        v_body   := case
                      when r.cause = 'sensor' then
                        format('The Pi is checking in, but no readings have arrived for %s. Check the sensor cable and the Pi''s log. %s', public.fmt_age(r.last_reading), v_when)
                      else
                        format('Nothing has arrived from this station for %s, not even a check-in. Check its power and Wi-Fi. %s', public.fmt_age(r.last_reading), v_when)
                    end;
        if r.action = 'reminder' then
          v_body := v_body || format(' Quiet since %s.', to_char(r.since at time zone 'America/Denver', 'Mon FMDD, FMHH12:MI AM'));
        end if;
      end if;

      if not p_dry_run then
        v_sent := public.send_alert(v_title, v_body, v_urgent);
      end if;
    end if;

    if not p_dry_run then
      -- if a message could not be handed over, keep the old status so the same message is tried again next time
      v_store := case when r.action <> 'none' and not v_sent then coalesce(r.old_status, 'ok') else r.new_status end;
      insert into public.alert_state (alert_key, status, since, last_notified)
      values (r.alert_key, v_store, now(), case when v_sent then now() end)
      on conflict (alert_key) do update
        set status = excluded.status,
            since = case when alert_state.status is distinct from excluded.status then now() else alert_state.since end,
            last_notified = case when v_sent then now() else alert_state.last_notified end;
    end if;

    r_key := r.alert_key;
    r_status := r.new_status;
    r_action := r.action;
    r_message := coalesce(v_title || ' - ' || v_body, '');
    return next;
  end loop;
end
$fn$;

-- silence (or turn back on) one watched thing: select public.mute_alert('station:meter-01', true);
create or replace function public.mute_alert(p_key text, p_muted boolean default true)
returns void
language sql
set search_path = public
as $fn$
  insert into public.alert_state (alert_key, status, muted) values (p_key, 'ok', p_muted)
  on conflict (alert_key) do update set muted = excluded.muted;
$fn$;

-- only Supabase's own jobs call these (not the website's public key)
revoke all on function public.fmt_age(timestamptz) from public, anon, authenticated;
revoke all on function public.send_alert(text, text, boolean) from public, anon, authenticated;
revoke all on function public.check_alerts(boolean) from public, anon, authenticated;
revoke all on function public.mute_alert(text, boolean) from public, anon, authenticated;

-- ===== STEPS: one at a time, copy each statement WITHOUT the leading "--" ==================================================
-- Which channel: Telegram (free, reliable push to your phone: recommended). ntfy is the default only because it needs no account,
-- but it is a poor fit here: the public ntfy.sh server limits messages per IP address, and Supabase sends from shared
-- addresses, so alerts can fail with a 429 daily message / quota reached error. Discord and Slack webhooks also work.
-- Telegram setup (the channel in use):
--   1. In Telegram, message @BotFather, send /newbot, follow the prompts, and copy the bot token it gives you.
--   2. Send any message to your new bot, then open https://api.telegram.org/bot<TOKEN>/getUpdates in a browser and find
--      "chat":{"id":NUMBER}. That number is the chat id.
--   3. Save both in the settings row:
--   update public.alert_settings set kind = 'telegram', token = 'PASTE-BOT-TOKEN', topic = 'PASTE-CHAT-ID', enabled = true where id = 1;
-- Try it (sends one real message):
--   select public.send_alert('Test', 'Hello from the noise monitor', false);
-- If nothing arrives, read what went wrong, and what the server answered:
--   select last_error, last_error_at from public.alert_settings;
--   select id, status_code, content from net._http_response order by id desc limit 5;
-- See what the quiet-Pi check would say right now, sending and saving nothing:
--   select * from public.check_alerts(true);
-- Quiet-Pi line: a station with no reading for quiet_minutes (20) is "quiet". Fire drill (every station looks quiet), then back:
--   update public.alert_settings set quiet_minutes = 0 where id = 1;     -- then wait for the next run
--   update public.alert_settings set quiet_minutes = 20 where id = 1;
