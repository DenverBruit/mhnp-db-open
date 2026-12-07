-- 311 FILER PI (Nov 2026)
--
-- Until now every meter filed its own station's 311 reports, which means running a full Chromium browser on the meter. A Pi Zero 2
-- (512 MB) can't do that safely next to the sound-recognition model, so one Pi at home (the "filer", hostname mhnp-311) files the
-- reports for every station, and the meters only measure.
--
-- What this file does:
--   * devices.role: 'meter' (every Pi today, the default) or 'filer';
--   * pending_reports.claimed_by: which Pi picked a report up. Only that Pi can move it on (submitting, the outcome) or put it back
--     after a restart, so a meter and the filer can both be running during the switch-over without ever filing one report twice;
--   * the five 311-queue functions the Pis call, rewritten: a meter still sees only its own station; the filer sees every station;
--   * device_report_context: for a report the filer has picked up, the station row (with the private address the form needs), the
--     station's reports filed today (the daily limit) and today's event numbers from noise_logs (what the meter used to count itself);
--   * issue_filer_token: makes the filer's token (SQL editor only).
-- Nothing changes for a meter: same functions, same arguments, same answers.
--
-- RUN: this whole file in the Supabase SQL editor. Safe to run again. If you ever run device_auth.sql again, run this file after it
-- (device_auth.sql puts back the meter-only versions; whats_installed shows report_filer.sql as PARTLY until you do).
--
-- THEN, for the filer Pi (once it's built):
--   select public.issue_filer_token('PASTE-THE-SERIAL');      -- copy the mhnd_... value: it is shown only once
-- To stop a meter filing, set FILE_311="0" in its .env (new meters get that from setup.sh).

alter table public.devices add column if not exists role text not null default 'meter';
do $c$ begin
  alter table public.devices add constraint devices_role_check check (role in ('meter', 'filer'));
exception when duplicate_object then null; end $c$;

alter table public.pending_reports add column if not exists claimed_by text;   -- hardware_serial of the Pi that picked it up

-- ----- 311 queue -----------------------------------------------------------------------------------------------------------------
-- Which reports a Pi may touch: a meter only its own station's; the filer any station's.
create or replace function public._device_may_file(d public.devices, p_station_id text)
returns boolean
language sql immutable
as $fn$
  select d.role = 'filer' or (d.station_id is not null and d.station_id = p_station_id);
$fn$;
revoke all on function public._device_may_file(public.devices, text) from public, anon, authenticated;

-- After a restart, only the reports THIS Pi had picked up:
--   'submitting' -> 'unconfirmed' (Submit may have been clicked: never file again automatically),
--   'processing' -> 'pending' (the form was never submitted: safe to try again).
-- Reports picked up before claimed_by existed (claimed_by null) are treated as their station's meter's, as before.
create or replace function public.device_reports_recover(p_token text)
returns void
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  d public.devices := public._device_from_token(p_token);
begin
  update public.pending_reports
     set status = 'unconfirmed', processed_at = now(),
         message = 'The Pi restarted while submitting this report. The case may or may not exist: check before filing again.'
   where status = 'submitting'
     and (claimed_by = d.hardware_serial or (claimed_by is null and d.role = 'meter' and station_id = d.station_id));
  update public.pending_reports set status = 'pending', claimed_by = null
   where status = 'processing'
     and (claimed_by = d.hardware_serial or (claimed_by is null and d.role = 'meter' and station_id = d.station_id));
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
  if d.role <> 'filer' and d.station_id is null then return '[]'::jsonb; end if;
  select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at), '[]'::jsonb) into out
    from (select * from public.pending_reports p
           where p.status = 'pending' and public._device_may_file(d, p.station_id)
           order by p.created_at
           limit greatest(1, least(coalesce(p_limit, 5), 20))) r;
  return out;
end
$fn$;

-- pending -> processing (claim; records which Pi) and processing -> submitting (just before Submit Case; only the Pi that claimed it).
-- True only if this call made the change, so two Pis (or a retry) can never both claim a report.
create or replace function public.device_report_step(p_token text, p_id text, p_from text, p_to text)
returns boolean
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  d public.devices := public._device_from_token(p_token);
  n integer;
begin
  if p_from = 'pending' and p_to = 'processing' then
    update public.pending_reports set status = 'processing', claimed_by = d.hardware_serial
     where id::text = p_id and status = 'pending' and public._device_may_file(d, station_id);
  elsif p_from = 'processing' and p_to = 'submitting' then
    update public.pending_reports set status = 'submitting'
     where id::text = p_id and status = 'processing' and public._device_may_file(d, station_id)
       and (claimed_by = d.hardware_serial or (claimed_by is null and d.role = 'meter'));
  else
    raise exception 'status change % -> % is not allowed', p_from, p_to;
  end if;
  get diagnostics n = row_count;
  return n > 0;
end
$fn$;

-- The outcome: completed, failed, unconfirmed or rejected (only by the Pi that claimed it). A completed report can also record the
-- city's case number. The case number is not shown on the website: pending_reports is not readable with the public key.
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
   where id::text = p_id and status in ('processing', 'submitting') and public._device_may_file(d, station_id)
     and (claimed_by = d.hardware_serial or (claimed_by is null and d.role = 'meter'));
  get diagnostics n = row_count;
  return n > 0;
end
$fn$;

-- How many reports this Pi's station has filed (all time, or since a moment): a meter's daily limit. Unchanged for meters; the filer
-- has no station of its own (0), and gets each station's count from device_report_context instead.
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

-- Everything the filer needs to fill in the form for a report it has picked up: the station row (with the private address), how many
-- of that station's reports went in today (Denver day), and today's numbers from noise_logs, counted the way the meter counts them
-- (events of class A or A_LF that are not sirens; LF-only events separately; the loudest peak; the busiest Denver hour).
create or replace function public.device_report_context(p_token text, p_id text)
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $fn$
declare
  d public.devices := public._device_from_token(p_token);
  rep public.pending_reports;
  v_start timestamptz := date_trunc('day', now() at time zone 'America/Denver') at time zone 'America/Denver';
  v_end timestamptz := (date_trunc('day', now() at time zone 'America/Denver') + interval '1 day') at time zone 'America/Denver';
  st jsonb;
  v_count integer; v_lf integer; v_peak real; v_hour integer; v_done integer;
begin
  select * into rep from public.pending_reports p
   where p.id::text = p_id and p.status in ('processing', 'submitting') and p.claimed_by = d.hardware_serial;
  if not found then
    raise exception 'report % is not being filed by this Pi', p_id;
  end if;
  select to_jsonb(s) into st from public.stations s where s.id = rep.station_id;
  select count(*), max(coalesce(n.peak_dba, n.dba)) into v_count, v_peak
    from public.noise_logs n
   where n.station_id = rep.station_id and n."timestamp" >= v_start and n."timestamp" < v_end
     and n.event_class in ('A', 'A_LF') and n.is_siren is not true;
  select count(*) into v_lf
    from public.noise_logs n
   where n.station_id = rep.station_id and n."timestamp" >= v_start and n."timestamp" < v_end
     and n.event_class = 'LF' and n.is_siren is not true;
  select h into v_hour from (
    select extract(hour from n."timestamp" at time zone 'America/Denver')::int as h, count(*) as c
      from public.noise_logs n
     where n.station_id = rep.station_id and n."timestamp" >= v_start and n."timestamp" < v_end
       and n.event_class in ('A', 'A_LF') and n.is_siren is not true
     group by 1 order by 2 desc, 1 limit 1) x;
  select count(*) into v_done from public.pending_reports p
   where p.station_id = rep.station_id and p.status = 'completed' and p.processed_at >= v_start;
  return jsonb_build_object(
    'station_id', rep.station_id,
    'station', st,
    'completed_today', v_done,
    'summary', jsonb_build_object('count', v_count, 'lf_count', v_lf, 'peak_dba', coalesce(v_peak, 0), 'busiest_hour', v_hour,
                                  'date', to_char(now() at time zone 'America/Denver', 'YYYY-MM-DD')));
end
$fn$;

-- Anyone holding the public key may CALL these (that is how the Pis reach them), but each one does nothing without a valid token.
do $grants$
declare
  f text;
begin
  foreach f in array array[
    'public.device_reports_recover(text)', 'public.device_pending_reports(text, integer)',
    'public.device_report_step(text, text, text, text)', 'public.device_report_finish(text, text, text, text, text)',
    'public.device_completed_count(text, timestamptz)', 'public.device_report_context(text, text)'
  ] loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated, service_role', f);
  end loop;
end
$grants$;

-- ----- for YOU, in the SQL editor only (the public key cannot call this) ---------------------------------------------------------
-- The filer's token: like issue_device_token, but the Pi gets no station and files for every station. Shows the token ONCE.
-- Running it again for the same Pi makes a new token (the old one stops working). Cut it off with revoke_device_token as usual.
create or replace function public.issue_filer_token(p_serial text)
returns text
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  v_token text := public.issue_device_token(p_serial, null);
begin
  update public.devices set role = 'filer', station_id = null where hardware_serial = trim(p_serial);
  return v_token;
end
$fn$;
revoke all on function public.issue_filer_token(text) from public, anon, authenticated;

-- Check:
--   select hardware_serial, station_id, role, last_seen from public.devices order by role, station_id;
