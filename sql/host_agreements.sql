-- HOST SIGN-UPS: the host page (host.html) saves a filled-in host agreement straight to Supabase, so there is no paper form.
--
-- What this creates
--   * public.host_agreements: a PRIVATE table. The website's public key may only ADD a row (name, contact details, the monitor's
--     address, a few yes/no answers, the "I agree" box and a typed signature). It can never read, change or delete one, so the
--     public key can't be used to see anyone's address. You read them in Supabase: Table Editor > host_agreements.
--   * Limits the database enforces however a request arrives (like form_guards.sql does for the contact form): field lengths,
--     a plausible email, the "I agree" box must be ticked, at most 3 sign-ups a day from one email and 20 an hour in total,
--     the time stamp is always the database's own, and the columns you fill in yourself (status, monitor ID, install date,
--     your countersignature, notes) always start empty however the request was made.
--   * check_new_hosts(): a Telegram alert (through your existing send_alert) when someone signs up. The alert gives the name and
--     the yes/no answers only, never the address, phone or email.
--
-- agreement_version records WHICH wording the host agreed to (the page sends e.g. 'host-2026-10-12'). If you ever change the
-- terms on host.html, change HOST_AGREEMENT_VERSION in the page too, so older sign-ups still show the version they agreed to.
--
-- Dec 1 2026: the guest Wi-Fi question is back (column guest_wifi, which was never dropped), next to the Wi-Fi-signal one: hosts are
-- asked to put the monitor on a guest network, so a stolen monitor doesn't carry their main Wi-Fi password. No table change: this
-- file only adds the answer to the new-host alert. The site can go live before or after it (the column, its limit and its
-- insert permission already exist).
-- Nov 29 2026: the "guest Wi-Fi network?" question was replaced by "does your Wi-Fi reach the outside spot?" (new column wifi_reach).
-- The Pi Zero's Wi-Fi is 2.4 GHz only, which nearly every router offers, so what decides a site is the signal at the spot. The old
-- guest_wifi column stays (earlier sign-ups keep their answer; the page no longer sends it). Run this file BEFORE the website
-- change that sends wifi_reach, or sign-ups fail until you do.
-- Nov 2 2026: added the "camera covering the spot?" answer (column camera). Hosts should have a doorbell or security camera
-- that covers the monitor, to deter and record tampering or theft. The project never sees or accesses the host's camera.
-- Oct 12 2026: added the "shaded spot?" answer (column shaded). If the table already exists, just paste the whole file again:
-- it adds the column and updates the limits, permissions and alert, and keeps every existing sign-up.
--
-- Paste the WHOLE file and run it once. Safe to run again. It sends nothing. Steps at the bottom are run one at a time.
-- Uses send_alert and alert_settings from quiet_pi_alerts.sql (already installed for the other alerts).

-- ===== PART 1: the table ====================================================================================================
create table if not exists public.host_agreements (
  id                 uuid primary key default gen_random_uuid(),
  created_at         timestamptz not null default now(),
  agreement_version  text        not null,
  -- from the host
  name               text        not null,
  email              text        not null,
  phone              text,
  address            text        not null,      -- private: never shown on the site
  best_time          text,                      -- best way or time to reach them
  outlet             text,                      -- 'yes' / 'no' / 'not_sure': an outdoor outlet within reach?
  guest_wifi         text,                      -- 'yes' / 'no' / 'not_sure': can the monitor join a guest network? (dropped from the form Nov 29 2026, asked again from Dec 1 2026)
  wifi_reach         text,                      -- 'yes' / 'no' / 'not_sure': does their Wi-Fi reach the outside spot?
  shaded             text,                      -- 'yes' / 'no' / 'not_sure': a spot out of direct sun most of the day?
  camera             text,                      -- 'yes' / 'no' / 'not_sure': a doorbell or security camera covering the spot?
  spot_notes         text,                      -- where they picture it going, anything we should know
  agreed             boolean     not null default false,
  signature          text        not null,      -- the name they typed as their signature
  -- filled in by you, in the Table Editor
  status             text        not null default 'new',   -- new / contacted / scheduled / installed / ended / declined
  station_id         text,                                 -- e.g. 'meter-03' once installed
  installed_on       date,
  project_signed_by  text,                                 -- your countersignature (your name)
  project_signed_on  date,
  ended_on           date,
  notes              text
);

-- For a table made before the shaded question existed:
alter table public.host_agreements add column if not exists shaded text;
-- For a table made before the camera question existed:
alter table public.host_agreements add column if not exists camera text;
-- For a table made before the Wi-Fi-signal question existed:
alter table public.host_agreements add column if not exists wifi_reach text;

do $do$
begin
  alter table public.host_agreements drop constraint if exists host_agreements_limits;
  alter table public.host_agreements add constraint host_agreements_limits check (
        char_length(name)                        between 1 and 120
    and char_length(email)                       between 3 and 254
    and email ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$'
    and char_length(coalesce(phone, ''))         <= 40
    and char_length(address)                     between 5 and 200
    and char_length(coalesce(best_time, ''))     <= 200
    and char_length(coalesce(spot_notes, ''))    <= 2000
    and char_length(signature)                   between 1 and 120
    and char_length(agreement_version)           between 1 and 40
    and (outlet     is null or outlet     in ('yes', 'no', 'not_sure'))
    and (guest_wifi is null or guest_wifi in ('yes', 'no', 'not_sure'))
    and (wifi_reach is null or wifi_reach in ('yes', 'no', 'not_sure'))
    and (shaded     is null or shaded     in ('yes', 'no', 'not_sure'))
    and (camera     is null or camera     in ('yes', 'no', 'not_sure'))
    and agreed is true
    and status in ('new', 'contacted', 'scheduled', 'installed', 'ended', 'declined')
  );
end
$do$;

create index if not exists host_agreements_email_time_idx on public.host_agreements (lower(email), created_at);
create index if not exists host_agreements_time_idx       on public.host_agreements (created_at);

-- ===== PART 2: who may do what ==============================================================================================
-- Row level security on, and the public key may only INSERT the host's own columns. No select, update or delete.
alter table public.host_agreements enable row level security;
revoke all on table public.host_agreements from anon, authenticated;
grant insert (agreement_version, name, email, phone, address, best_time, outlet, guest_wifi, wifi_reach, shaded, camera, spot_notes,
              agreed, signature)
  on public.host_agreements to anon, authenticated;

drop policy if exists host_agreements_public_insert on public.host_agreements;
create policy host_agreements_public_insert on public.host_agreements
  for insert to anon, authenticated
  with check (agreed is true and status = 'new');

-- Same helper as form_guards.sql (repeated here so this file works on its own): is this the website calling?
create or replace function public._is_public_request()
returns boolean
language sql
stable
set search_path = public
as $$
  select coalesce(
           nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role',
           nullif(current_setting('request.jwt.claim.role', true), ''),
           '') in ('anon', 'authenticated');
$$;

create or replace function public.host_agreements_guard()
returns trigger
language plpgsql
security definer                       -- so it can count rows the public key isn't allowed to read
set search_path = public, pg_temp
as $fn$
begin
  if not public._is_public_request() then
    return new;                        -- you, in the SQL editor or Table Editor: no limits
  end if;
  new.created_at        := now();
  new.status            := 'new';
  new.station_id        := null;
  new.installed_on      := null;
  new.project_signed_by := null;
  new.project_signed_on := null;
  new.ended_on          := null;
  new.notes             := null;
  if (select count(*) from public.host_agreements
       where lower(email) = lower(new.email) and created_at > now() - interval '1 day') >= 3 then
    raise exception 'Too many sign-ups from this address today. Please email us instead.' using errcode = 'P0001';
  end if;
  if (select count(*) from public.host_agreements where created_at > now() - interval '1 hour') >= 20 then
    raise exception 'The host form is busy. Please try again later.' using errcode = 'P0001';
  end if;
  return new;
end
$fn$;

drop trigger if exists host_agreements_guard on public.host_agreements;
create trigger host_agreements_guard before insert on public.host_agreements
  for each row execute function public.host_agreements_guard();

revoke all on function public.host_agreements_guard() from public, anon, authenticated;

-- ===== PART 3: the new-host alert ===========================================================================================
-- A bookmark: the newest sign-up already announced. A new column starts at "now", so installing this announces nothing old.
alter table public.alert_settings add column if not exists hosts_seen_at timestamptz not null default now();

-- check_new_hosts(true) is a dry run: it shows the message it would send and changes nothing.
create or replace function public.check_new_hosts(p_dry_run boolean default false)
returns text
language plpgsql
set search_path = public
as $fn$
declare
  cfg      public.alert_settings%rowtype;
  v_n      integer;
  v_newest timestamptz;
  v_lines  text;
  v_title  text;
  v_body   text;
  v_sent   boolean := false;
begin
  select * into cfg from public.alert_settings where id = 1;
  if not found then
    raise exception 'alert_settings is empty: run quiet_pi_alerts.sql first';
  end if;

  select count(*), max(h.created_at) into v_n, v_newest
    from public.host_agreements h
   where h.created_at > cfg.hosts_seen_at;
  if v_n = 0 then
    return 'no new hosts';
  end if;

  select string_agg(x.line, E'\n' order by x.created_at) into v_lines
    from (
      select h.created_at,
             left(translate(regexp_replace(h.name, '\s+', ' ', 'g'), '<>@*_`[]', ''), 60)
             || ' | outlet: '     || coalesce(replace(h.outlet, '_', ' '), '?')
             || ' | Wi-Fi reaches: ' || coalesce(replace(h.wifi_reach, '_', ' '), '?')
             || ' | guest Wi-Fi: '   || coalesce(replace(h.guest_wifi, '_', ' '), '?')
             || ' | shaded: '      || coalesce(replace(h.shaded, '_', ' '), '?')
             || ' | camera: '      || coalesce(replace(h.camera, '_', ' '), '?')
             || case when coalesce(h.spot_notes, '') <> '' then ' | left notes' else '' end as line
        from public.host_agreements h
       where h.created_at > cfg.hosts_seen_at
       order by h.created_at
       limit 5
    ) x;

  v_title := case when v_n = 1 then 'New monitor host signed up' else v_n || ' new monitor hosts signed up' end;
  v_body  := v_lines
             || case when v_n > 5 then E'\n...and ' || (v_n - 5) || ' more' else '' end
             || E'\nAddress and contact details: Supabase > Table Editor > host_agreements.';

  if p_dry_run then
    return v_title || E'\n' || v_body;
  end if;

  v_sent := public.send_alert(v_title, v_body, true);
  if v_sent then
    update public.alert_settings set hosts_seen_at = v_newest where id = 1;
    return 'sent: ' || v_title;
  end if;
  return 'could not send (see alert_settings.last_error): ' || v_title;
end
$fn$;

revoke all on function public.check_new_hosts(boolean) from public, anon, authenticated;

-- ===== STEPS: run these one at a time, WITHOUT the leading "--" ============================================================
-- Step 1: fill in the form on milehighnoiseproject.org/host.html yourself (use your own details), then:
--   select id, created_at, name, status from public.host_agreements order by created_at desc limit 5;
--   select public.check_new_hosts(true);          -- dry run: the message it would send
--   select public.check_new_hosts();              -- sends it, and moves the bookmark
--   delete from public.host_agreements where email = '<the email you used>';   -- remove your test row
-- Step 2: make the alert run by itself every 5 minutes:
--   select cron.schedule('new-host-alert', '*/5 * * * *', 'select public.check_new_hosts()');
-- Step 3 (optional check): the public key really can't read the table. This should fail with "permission denied":
--   begin; set local role anon; select * from public.host_agreements limit 1; rollback;
--
-- After an install, fill in status = 'installed', station_id, installed_on, project_signed_by and project_signed_on on that row
-- in the Table Editor. That row is the signed agreement.
-- To stop the alert:  select cron.unschedule('new-host-alert');
