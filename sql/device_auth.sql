-- DEVICE LOGINS + DUPLICATE GUARD
--
-- Until now every Pi used the Supabase SECRET key, which skips every permission check. A Pi sits on someone else's property, so
-- one stolen Pi or SD card would have given full read and write access to the whole database. After this:
--   * each Pi holds the PUBLIC (publishable) key, which the website already shows to everyone, plus its OWN device token;
--   * a Pi can only do the handful of things a monitor needs, and only for the station it is assigned to:
--       add readings, say it is alive (with its health), read its own station row, and work its own 311 queue;
--   * a lost or stolen Pi is cut off with one statement (revoke_device_token), without touching the other Pis;
--   * the database keeps only a SHA-256 hash of each token, so even a copy of the devices table does not reveal a token.
-- It also stops duplicate events: if a reading reaches Supabase but the Pi never hears back, the Pi sends it again later; that
-- second copy is now ignored instead of being counted twice.
--
-- Order: PART 1 (whole) -> PART 2 (whole) -> give each Pi its token and the new main.py (STEPS) -> PART 3 once EVERY Pi has switched.
-- Parts 1 and 2 change nothing for Pis still on the old main.py and secret key, so you can switch the Pis one at a time.
-- Safe to run again.
-- (Nov 2026: device_report_finish also takes the city's 311 case number. If you ran an earlier version of this file, run it again.)
-- (Nov 2026: later files replace some of these functions. If you run this file again, run calibration.sql and then
--  report_filer.sql right after it; otherwise whats_installed shows them as PARTLY. On Nov 7 2026 a re-run had put back the old
--  device_station / device_seen, so Pis' calibration and restart details weren't being recorded until calibration.sql was re-run.)

-- ===== PART 1: token columns and the functions the Pis call ==========================================================================
alter table public.devices add column if not exists token_hash text;            -- SHA-256 of the token, hex; null = no access
alter table public.devices add column if not exists token_issued_at timestamptz;
create unique index if not exists devices_token_hash_idx on public.devices (token_hash) where token_hash is not null;

-- the health columns (same as devices_health.sql, repeated so this file works on its own)
alter table public.devices add column if not exists cpu_temp_c real;
alter table public.devices add column if not exists cpu_temp_max_c real;
alter table public.devices add column if not exists throttled text;
alter table public.devices add column if not exists throttled_now boolean;
alter table public.devices add column if not exists throttled_since_boot boolean;
alter table public.devices add column if not exists fan_on boolean;

-- the noise_logs columns the Pis send (already there if the earlier migrations ran; then these do nothing)
alter table public.noise_logs add column if not exists event_class text;
alter table public.noise_logs add column if not exists audio_group text;
alter table public.noise_logs add column if not exists audio_labels jsonb;

-- Which device is calling? Every device function starts here. Not callable from outside.
create or replace function public._device_from_token(p_token text)
returns public.devices
language plpgsql stable security definer
set search_path = public, pg_temp
as $fn$
declare
  d public.devices;
begin
  if p_token is null or length(p_token) < 32 then
    raise exception 'invalid device token' using errcode = '28000';             -- the API answers 403
  end if;
  select * into d from public.devices where token_hash = encode(sha256(convert_to(p_token, 'UTF8')), 'hex');
  if not found then
    raise exception 'invalid device token' using errcode = '28000';
  end if;
  return d;
end
$fn$;
revoke all on function public._device_from_token(text) from public, anon, authenticated;

-- Which station am I, and what does it look like? (replaces reading `devices` and `stations` directly; includes the private address
-- the 311 filer needs, for this Pi's own station only)
create or replace function public.device_station(p_token text)
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $fn$
declare
  d public.devices := public._device_from_token(p_token);
  s jsonb;
begin
  if d.station_id is not null then
    select to_jsonb(st) into s from public.stations st where st.id = d.station_id;
  end if;
  return jsonb_build_object('hardware_serial', d.hardware_serial, 'station_id', d.station_id, 'station', s);
end
$fn$;

-- "I'm alive", with the Pi's health. last_seen is the DATABASE's clock, so a Pi with a wrong clock cannot fake it.
create or replace function public.device_seen(p_token text, p_health jsonb default null)
returns void
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  d public.devices := public._device_from_token(p_token);
begin
  if p_health is null or p_health = '{}'::jsonb then
    update public.devices set last_seen = now() where hardware_serial = d.hardware_serial;
  else
    update public.devices set
      last_seen            = now(),
      cpu_temp_c           = (p_health->>'cpu_temp_c')::real,
      cpu_temp_max_c       = (p_health->>'cpu_temp_max_c')::real,
      throttled            = left(p_health->>'throttled', 16),
      throttled_now        = (p_health->>'throttled_now')::boolean,
      throttled_since_boot = (p_health->>'throttled_since_boot')::boolean,
      fan_on               = (p_health->>'fan_on')::boolean
    where hardware_serial = d.hardware_serial;
  end if;
end
$fn$;

-- One reading (routine or event) for THIS Pi's station. Returns true if it was stored, false if it was a copy already stored.
-- The station comes from the token, never from the Pi, so a Pi cannot write into another station's data.
-- Sound labels are not stored (label_privacy.sql, Dec 2 2026): audio_group and audio_labels are always blank.
create or replace function public.device_push_reading(p_token text, p_row jsonb)
returns boolean
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  d   public.devices := public._device_from_token(p_token);
  ts  timestamptz;
  a   real;
  c   real;
  n   integer;
begin
  if d.station_id is null then
    raise exception 'device % has no station assigned', d.hardware_serial;    -- the API answers 400; the Pi keeps the event
  end if;
  ts := (p_row->>'timestamp')::timestamptz;
  a  := (p_row->>'dba')::real;
  c  := (p_row->>'dbc')::real;
  if ts is null or a is null or c is null then
    raise exception 'timestamp, dba and dbc are required';
  end if;
  if ts > now() + interval '10 minutes' then
    raise exception 'timestamp % is in the future', ts;
  end if;
  if a < 0 or a > 160 or c < 0 or c > 160 then
    raise exception 'level out of range (dBA %, dBC %)', a, c;
  end if;
  insert into public.noise_logs (station_id, "timestamp", dba, dbc, is_siren, event_class, audio_group, audio_labels)
  values (d.station_id, ts, a, c,
          coalesce((p_row->>'is_siren')::boolean, false),
          nullif(left(p_row->>'event_class', 16), ''),
          null, null)   -- no sound labels are stored (label_privacy.sql)
  on conflict do nothing;                                                     -- a copy of a stored reading (PART 2's index)
  get diagnostics n = row_count;
  return n > 0;
end
$fn$;

-- The numbers describing one event's sound (only while AUDIO_CAPTURE=1; see audio_samples.sql), for THIS Pi's station.
create or replace function public.device_push_audio_sample(p_token text, p_row jsonb)
returns void
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  d public.devices := public._device_from_token(p_token);
begin
  if d.station_id is null then
    raise exception 'device % has no station assigned', d.hardware_serial;
  end if;
  if to_regclass('public.audio_samples') is null then
    raise exception 'audio_samples table is missing (run audio_samples.sql)';
  end if;
  execute $q$
    insert into public.audio_samples (station_id, event_ts, dba, dbc, event_class, feature_kind, feature_dim, features, bands_db,
                                      rms_dbfs, peak, clip_frac, audio_group, peak_scores)
    select $1, r.event_ts, r.dba, r.dbc, r.event_class, r.feature_kind, r.feature_dim, r.features, r.bands_db,
           r.rms_dbfs, r.peak, r.clip_frac, r.audio_group, r.peak_scores
    from jsonb_populate_record(null::public.audio_samples, $2) r
  $q$ using d.station_id, p_row;
end
$fn$;

-- ----- 311 queue: only rows of THIS Pi's station, only the status changes the filer makes -----------------------------------------
-- After a restart: 'submitting' -> 'unconfirmed' (Submit may have been clicked: never file again automatically),
--                  'processing' -> 'pending' (the form was never submitted: safe to try again).
create or replace function public.device_reports_recover(p_token text)
returns void
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  d public.devices := public._device_from_token(p_token);
begin
  if d.station_id is null then return; end if;
  update public.pending_reports
     set status = 'unconfirmed', processed_at = now(),
         message = 'The Pi restarted while submitting this report. The case may or may not exist: check before filing again.'
   where station_id = d.station_id and status = 'submitting';
  update public.pending_reports set status = 'pending'
   where station_id = d.station_id and status = 'processing';
end
$fn$;

create or replace function public.device_pending_reports(p_token text, p_limit integer default 5)
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $fn$
declare
  d public.devices := public._device_from_token(p_token);
  out jsonb;
begin
  if d.station_id is null then return '[]'::jsonb; end if;
  select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at), '[]'::jsonb) into out
    from (select * from public.pending_reports
           where station_id = d.station_id and status = 'pending'
           order by created_at
           limit greatest(1, least(coalesce(p_limit, 5), 20))) r;
  return out;
end
$fn$;

-- pending -> processing (claim) and processing -> submitting (just before Submit Case). True only if this call made the change,
-- so two Pis (or a retry) can never both claim a report.
create or replace function public.device_report_step(p_token text, p_id text, p_from text, p_to text)
returns boolean
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  d public.devices := public._device_from_token(p_token);
  n integer;
begin
  if not ((p_from = 'pending' and p_to = 'processing') or (p_from = 'processing' and p_to = 'submitting')) then
    raise exception 'status change % -> % is not allowed', p_from, p_to;
  end if;
  update public.pending_reports set status = p_to
   where id::text = p_id and station_id = d.station_id and status = p_from;
  get diagnostics n = row_count;
  return n > 0;
end
$fn$;

-- The outcome: completed, failed, unconfirmed or rejected. A completed report can also record the city's case number
-- (read from the confirmation page), so the report can later be matched to Denver's open 311 file and its outcome checked.
-- The case number is not shown on the website: pending_reports is not readable with the public key.
alter table public.pending_reports add column if not exists case_number text;

-- The older version without p_case_number is removed first: leaving both would make the call ambiguous. Pis still on the
-- older main.py keep working, because the new parameter is optional.
drop function if exists public.device_report_finish(text, text, text, text);
create or replace function public.device_report_finish(p_token text, p_id text, p_status text, p_message text default '', p_case_number text default null)
returns boolean
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  d public.devices := public._device_from_token(p_token);
  n integer;
begin
  if p_status not in ('completed', 'failed', 'unconfirmed', 'rejected') then
    raise exception 'status % is not an outcome', p_status;
  end if;
  update public.pending_reports
     set status = p_status, processed_at = now(), message = left(coalesce(p_message, ''), 300),
         case_number = case when p_status = 'completed' then left(nullif(btrim(p_case_number), ''), 40) else null end
   where id::text = p_id and station_id = d.station_id and status in ('processing', 'submitting');
  get diagnostics n = row_count;
  return n > 0;
end
$fn$;

-- How many reports this station has filed (all time, or since a moment): for the daily limit.
create or replace function public.device_completed_count(p_token text, p_since timestamptz default null)
returns integer
language plpgsql stable security definer
set search_path = public, pg_temp
as $fn$
declare
  d public.devices := public._device_from_token(p_token);
  n integer;
begin
  select count(*) into n from public.pending_reports
   where station_id = d.station_id and status = 'completed' and (p_since is null or processed_at >= p_since);
  return n;
end
$fn$;

-- Anyone holding the public key may CALL these (that is how the Pis reach them), but each one does nothing without a valid token.
do $grants$
declare
  f text;
begin
  foreach f in array array[
    'public.device_station(text)', 'public.device_seen(text, jsonb)', 'public.device_push_reading(text, jsonb)',
    'public.device_push_audio_sample(text, jsonb)', 'public.device_reports_recover(text)', 'public.device_pending_reports(text, integer)',
    'public.device_report_step(text, text, text, text)', 'public.device_report_finish(text, text, text, text, text)',
    'public.device_completed_count(text, timestamptz)'
  ] loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated, service_role', f);
  end loop;
end
$grants$;

-- ----- for YOU, in the SQL editor only (the public key cannot call these) ------------------------------------------------------
-- Give a Pi a token (and optionally its station). Shows the token ONCE: copy it into the Pi's .env as DEVICE_TOKEN.
-- Running it again for the same Pi makes a new token and the old one stops working at once (that is how you rotate one).
create or replace function public.issue_device_token(p_serial text, p_station_id text default null)
returns text
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  v_token text;
begin
  if coalesce(trim(p_serial), '') = '' then
    raise exception 'give the Pi''s hardware serial (setup.sh prints it; or: grep Serial /proc/cpuinfo)';
  end if;
  if p_station_id is not null and not exists (select 1 from public.stations where id = p_station_id) then
    raise exception 'no station called %', p_station_id;
  end if;
  -- 2 x 122 random bits from the database's secure random generator
  v_token := 'mhnd_' || replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
  insert into public.devices (hardware_serial, station_id, token_hash, token_issued_at)
  values (trim(p_serial), p_station_id, encode(sha256(convert_to(v_token, 'UTF8')), 'hex'), now())
  on conflict (hardware_serial) do update
    set token_hash = excluded.token_hash,
        token_issued_at = excluded.token_issued_at,
        station_id = coalesce(excluded.station_id, public.devices.station_id);
  return v_token;
end
$fn$;

-- Cut a Pi off (lost, stolen, retired). Its readings stay; it just cannot send anything new until you issue it a new token.
create or replace function public.revoke_device_token(p_serial text)
returns void
language sql volatile security definer
set search_path = public, pg_temp
as $fn$
  update public.devices set token_hash = null where hardware_serial = trim(p_serial);
$fn$;

revoke all on function public.issue_device_token(text, text) from public, anon, authenticated;
revoke all on function public.revoke_device_token(text) from public, anon, authenticated;

-- ===== PART 2: the duplicate guard ====================================================================================================
-- A duplicate is an EXACT copy: same station, same time to the millisecond, same dBA, same dBC, same event class. Distinct readings
-- never match, so nothing real is removed. To see how many copies exist before running this part:
--   select count(*) - count(distinct (station_id, "timestamp", dba, dbc, coalesce(event_class, ''))) as copies from public.noise_logs;
delete from public.noise_logs a
 using public.noise_logs b
 where a.station_id = b.station_id
   and a."timestamp" = b."timestamp"
   and a.dba = b.dba and a.dbc = b.dbc
   and coalesce(a.event_class, '') = coalesce(b.event_class, '')
   and a.ctid > b.ctid;                                                       -- keep one of each

create unique index if not exists noise_logs_no_copies_idx
  on public.noise_logs (station_id, "timestamp", dba, dbc, (coalesce(event_class, '')));

-- ===== STEPS: one at a time, copy each statement WITHOUT the leading "--" =============================================================
-- Step 1: for each Pi, make its token (the serial is in devices.hardware_serial; meter-01's Pi is already there):
--   select hardware_serial, station_id, last_seen, token_issued_at from public.devices order by station_id;
--   select public.issue_device_token('PASTE-THE-SERIAL', 'meter-01');
--         Copy the long mhnd_... value it returns. It is shown only this once (only its hash is stored).
-- Step 2: on that Pi (Raspberry Pi Connect shell), store it and switch to the public key:
--   cd ~/Documents && ./setup.sh token
--         It asks for the token, sets SUPABASE_KEY to the public key, and restarts noise_monitor.service. Copy the new main.py and
--         setup.sh over first. Then watch:  journalctl -u noise_monitor.service -f   ("Device login OK ... station meter-01").
-- Step 3: check it is reporting through its token (last_seen should move every 5 minutes, new readings keep arriving):
--   select hardware_serial, station_id, last_seen, cpu_temp_c from public.devices order by station_id;
--   select station_id, max("timestamp") from public.noise_logs group by 1;
--
-- Lost or stolen Pi:
--   select public.revoke_device_token('PASTE-THE-SERIAL');

-- ===== PART 3: ONLY after EVERY Pi runs the new main.py with its own token ============================================================
-- The public key loses any direct write access to the monitor tables (the website never writes them; it only reads noise_logs and
-- adds contacts and 311 requests, which stay as they are). Then the secret key is no longer needed on any Pi.
--   revoke insert, update, delete on public.noise_logs from anon, authenticated;
--   revoke insert, update, delete on public.devices from anon, authenticated;
--   revoke select on public.devices from anon, authenticated;
--   revoke update, delete on public.pending_reports from anon, authenticated;
--
-- Then retire the secret key the Pis used: Supabase dashboard -> Project Settings -> API Keys -> Secret keys: create a new secret
-- key (for your own scripts, if any), then delete the old one. The Pis keep working because they no longer use it. Check the site
-- and the alerts still work afterwards (they run inside the database, not on a key).
