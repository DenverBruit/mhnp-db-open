DECIDE = """with watched as (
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
    order by j.alert_key"""

STORE_EXPR = "case when r.action <> 'none' and not v_sent then coalesce(r.old_status, 'ok') else r.new_status end"

UPSERT = """insert into public.alert_state (alert_key, status, since, last_notified)
      values (r.alert_key, v_store, now(), case when v_sent then now() end)
      on conflict (alert_key) do update
        set status = excluded.status,
            since = case when alert_state.status is distinct from excluded.status then now() else alert_state.since end,
            last_notified = case when v_sent then now() else alert_state.last_notified end;"""

SETUP = f"""-- QUIET-Pi ALERTS: setup. You can paste this WHOLE file into the Supabase SQL editor and run it once. It only creates things
-- (two small tables and a few functions), is safe to run again, and sends nothing by itself. Steps 1 to 8 below are commented-out
-- statements to run one at a time.
--
-- What it watches, every 10 minutes once scheduled:
--   * Each ACTIVE station that has a Pi assigned (stations.is_active, with a row in devices). It is "quiet" when no reading has arrived
--     for 20 minutes. If the Pi is still checking in (devices.last_seen) the message says the SENSOR is silent; if not, the Pi is OFFLINE.
--   * The database size. It warns at 400 MB of the free tier's 500 MB, so what happened before the retention work cannot sneak up again.
-- You get one message when something goes wrong, one reminder a day while it stays wrong, and one when it recovers. No repeats.
--
-- Where messages go: Telegram (free, reliable push to your phone: recommended), a Slack or Discord webhook, or ntfy. ntfy's free server
-- counts messages per IP address, and Supabase shares its addresses with other projects, so ntfy often refuses with "429 daily message
-- quota reached" however little you send. Change the channel any time (Step 2 shows how to get the Telegram values):
--   update public.alert_settings set kind = 'telegram', token = '<bot token>', topic = '<chat id>' where id = 1;
--   update public.alert_settings set kind = 'slack', url = 'https://hooks.slack.com/services/...' where id = 1;         -- or kind = 'discord'
--   update public.alert_settings set quiet_minutes = 30 where id = 1;                                                -- how long is "quiet"
--   update public.alert_settings set enabled = false where id = 1;                                                    -- pause all alerts
--   update public.alert_settings set token = 'tk_...' where id = 1;                                                   -- optional ntfy access token

-- ===== PART 1: settings and memory ====================================================================================
create table if not exists public.alert_settings (
  id            integer primary key default 1 check (id = 1),   -- exactly one row
  enabled       boolean not null default true,
  kind          text    not null default 'ntfy' check (kind in ('ntfy', 'discord', 'slack', 'telegram')),
  url           text    not null default 'https://ntfy.sh',      -- the ntfy server, or the Discord or Slack webhook address
  topic         text,                                            -- ntfy: the private topic. Telegram: your chat id
  quiet_minutes integer not null default 20 check (quiet_minutes >= 0),
  remind_hours  integer not null default 24 check (remind_hours >= 1),
  db_limit_mb   integer not null default 400 check (db_limit_mb >= 50)
);

create table if not exists public.alert_state (
  alert_key     text primary key,                                -- 'station:meter-01' or 'database_size'
  status        text not null check (status in ('ok', 'problem')),
  since         timestamptz not null default now(),
  last_notified timestamptz,
  muted         boolean not null default false
);

-- Added later, and safe on a table made by an earlier version of this file: an optional ntfy access token, and the last send error.
alter table public.alert_settings add column if not exists token text;                -- ntfy access token, or the Telegram bot token
alter table public.alert_settings add column if not exists last_error text;
alter table public.alert_settings add column if not exists last_error_at timestamptz;

-- Telegram is a newer choice than the first version of this file knew about, so widen the list of allowed kinds on an existing table.
alter table public.alert_settings drop constraint if exists alert_settings_kind_check;
alter table public.alert_settings add constraint alert_settings_kind_check check (kind in ('ntfy', 'discord', 'slack', 'telegram'));

-- Nobody but the database owner and the secret key can read or change these (the public key gets nothing).
alter table public.alert_settings enable row level security;
alter table public.alert_state enable row level security;
revoke all on public.alert_settings from anon, authenticated;
revoke all on public.alert_state from anon, authenticated;

-- A private, hard-to-guess ntfy topic, made once. Your phone subscribes to it (Step 2).
insert into public.alert_settings (id, topic)
values (1, 'mhnp-' || substr(md5(random()::text || clock_timestamp()::text), 1, 20))
on conflict (id) do nothing;

-- ===== PART 2: helper functions ==========================================================================================
-- "47 minutes", "3 hours", "2 days"
create or replace function public.fmt_age(p_since timestamptz)
returns text
language sql
stable
set search_path = public
as $f$
  select case
    when p_since is null then 'a long time'
    when now() - p_since < interval '90 minutes' then greatest(round(extract(epoch from now() - p_since) / 60), 1)::int || ' minutes'
    when now() - p_since < interval '48 hours' then round(extract(epoch from now() - p_since) / 3600)::int || ' hours'
    else round(extract(epoch from now() - p_since) / 86400)::int || ' days'
  end
$f$;

-- Sends one message to the place chosen in alert_settings. Returns true if the request was handed to pg_net.
-- pg_net can only send JSON bodies, so ntfy gets its JSON form (posted to the server address, not to /topic); Telegram, Discord and
-- Slack all take JSON natively. Urgent messages buzz; "back online" messages arrive silently on Telegram. If something goes
-- wrong the reason is saved in alert_settings.last_error, so you can read it even when the editor hides warnings.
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
      body := jsonb_build_object('chat_id', cfg.topic, 'text', p_title || E'\\n' || p_message, 'disable_notification', not p_urgent));
  elsif cfg.kind = 'discord' then
    perform net.http_post(url := cfg.url, body := jsonb_build_object('content', '**' || p_title || '**' || E'\\n' || p_message));
  else
    perform net.http_post(url := cfg.url, body := jsonb_build_object('text', '*' || p_title || '*' || E'\\n' || p_message));
  end if;
  update public.alert_settings set last_error = null, last_error_at = null where id = 1 and last_error is not null;
  return true;
exception when others then
  raise warning 'send_alert failed: %', sqlerrm;
  update public.alert_settings set last_error = left(sqlerrm, 500), last_error_at = now() where id = 1;
  return false;
end
$fn$;

-- Silences (or un-silences) one thing, for example a station you know is down: select public.mute_alert('station:meter-02');
create or replace function public.mute_alert(p_key text, p_muted boolean default true)
returns void
language sql
set search_path = public
as $f$
  insert into public.alert_state (alert_key, status, muted) values (p_key, 'ok', p_muted)
  on conflict (alert_key) do update set muted = excluded.muted;
$f$;

-- ===== PART 3: the check itself ============================================================================================
-- check_alerts(true) is a dry run: it shows what it WOULD send and changes nothing.
create or replace function public.check_alerts(p_dry_run boolean default false)
returns table (r_key text, r_status text, r_action text, r_message text)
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
    {DECIDE}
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
      v_store := {STORE_EXPR};
      {UPSERT}
    end if;

    r_key := r.alert_key;
    r_status := r.new_status;
    r_action := r.action;
    r_message := coalesce(v_title || ' - ' || v_body, '');
    return next;
  end loop;
end
$fn$;

-- The public key must not be able to call any of these through the REST API.
revoke all on function public.fmt_age(timestamptz) from public, anon, authenticated;
revoke all on function public.send_alert(text, text, boolean) from public, anon, authenticated;
revoke all on function public.mute_alert(text, boolean) from public, anon, authenticated;
revoke all on function public.check_alerts(boolean) from public, anon, authenticated;

-- ===== STEPS: run these one at a time, in a fresh editor tab each time. Copy a statement WITHOUT the leading "--". ==========
-- Step 1 (once): pg_net sends the messages. It is usually already on; if Step 3 says the "net" schema is missing, turn it on under
--   Dashboard > Database > Extensions > pg_net.
-- Step 2: choose where messages go. Telegram is the easy reliable one:
--   a) In Telegram, message @BotFather, send /newbot, pick a name and a username. It replies with a token like 123456789:AA... Keep it private.
--   b) Open a chat with your new bot and send it any message, such as "hi".
--   c) In a browser open https://api.telegram.org/bot<YOUR TOKEN>/getUpdates and find "chat":{{"id":NUMBER}}. That number is your chat id.
--   d) update public.alert_settings set kind = 'telegram', token = '<YOUR TOKEN>', topic = '<CHAT ID>' where id = 1;
--   Slack or Discord instead: create an incoming webhook in that app, then
--   update public.alert_settings set kind = 'slack', url = '<webhook address>' where id = 1;     -- or kind = 'discord'
-- Step 3: send a test message. Your phone should buzz within a few seconds.
--   select public.send_alert('Test from the noise monitor', 'If you can read this, alerts work.');
--   If that returns false, the reason is saved here:
--   select last_error, last_error_at from public.alert_settings;
--   The service's own answer (200 means accepted; 401 or 404 means a wrong token or address; 429 means a rate limit; no status plus an error_msg means the request never got there):
--   select id, status_code, error_msg, left(content::text, 200) as reply, created from net._http_response order by created desc limit 3;
--   To see the raw database error with nothing catching it, call pg_net directly:
--   select net.http_post(url := 'https://ntfy.sh', body := jsonb_build_object('topic', (select topic from public.alert_settings where id = 1), 'title', 'Direct test', 'message', 'Hello'));
-- Tokens always go straight into the database with an update statement like the one in Step 2, never into a chat.
-- Step 4: dry run. This lists each station and the database, what state it is in, and the message it would send. Nothing is sent or saved.
--   select * from public.check_alerts(true);
-- Step 5: silence anything you already know is down (for example meter-02), so your first real run stays quiet about it. To hide a
--   retired station from the public map too, set it inactive instead: update public.stations set is_active = false where id = 'meter-03';
--   select public.mute_alert('station:meter-02');
-- Step 6: run it for real once. Anything wrong right now sends one message.
--   select * from public.check_alerts();
-- Step 7 (optional fire drill): make every station look quiet, then put it back. You should get a "quiet" message for each, then an "is back".
--   update public.alert_settings set quiet_minutes = 0 where id = 1;
--   select * from public.check_alerts();
--   update public.alert_settings set quiet_minutes = 20 where id = 1;
--   select * from public.check_alerts();
-- Step 8: make it run by itself every 10 minutes: run quiet_pi_alerts_schedule.sql.
"""

SCHEDULE = """-- QUIET-Pi ALERTS: schedule. Run this LAST, after Steps 1 to 6 in quiet_pi_alerts.sql. Safe to run again: the job is replaced by name.
-- Needs the pg_cron extension, which you already have. Times are UTC; this runs every 10 minutes.
do $do$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('quiet-pi-alerts', '*/10 * * * *', 'select public.check_alerts()');
    raise notice 'Scheduled: the quiet-Pi check runs every 10 minutes.';
  else
    raise notice 'pg_cron is not enabled yet. Enable it in Dashboard > Database > Extensions, then run this again.';
  end if;
end
$do$;
"""
O = "/MHNP/src/"
open(O + "quiet_pi_alerts.sql", "w").write(SETUP)
open(O + "quiet_pi_alerts_schedule.sql", "w").write(SCHEDULE)
open("/MHNP/tests/sql/alerts/stmts.py", "w").write(f"DECIDE = {DECIDE!r}\nSTORE_EXPR = {STORE_EXPR!r}\nUPSERT = {UPSERT!r}\n")
print(len(SETUP), "chars in the setup file;", len(SCHEDULE), "in the schedule file")
