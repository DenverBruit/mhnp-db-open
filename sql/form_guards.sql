-- FORM GUARDS: limits the database enforces on the two public forms, however a request arrives.
--
-- The contact form and the 311 button post straight from the visitor's browser to Supabase with the public key (which anyone can
-- read in the page source). Their length limits and the 30-second wait live only in the page, so a bot posting directly to the API
-- skips them. These rules are enforced by the database itself, on every insert that comes through the public API:
--
-- CONTACTS
--   * field lengths as on the form (name 120, email 254, neighbourhood 120, location 200, message 4,000), a plausible email,
--     district 1-11, and at most 20 volunteer choices;
--   * at most 3 messages an hour from the same email address, and 30 an hour in total (a real visitor never meets these);
--   * the time stamp is always the database's own (it can't be back-dated to dodge the limits).
--   Over a limit, the visitor sees the page's usual "Couldn't send your message, please try again" note.
--
-- 311 REQUESTS (the button stays open to everyone)
--   * a request always starts as 'pending' with no message, whatever was sent (before this, the public key could insert a row as
--     'completed' and inflate the public "reports filed" total);
--   * only for a real, active monitor (not a "Host wanted" placeholder);
--   * extra presses are quietly skipped, matching the page's "unless today's report has already gone in": while a request for that
--     monitor is already waiting or being filed; once its report has been filed today (Denver time), or may have been (unconfirmed);
--     after 3 requests for it today (tries that failed, or were refused, do not use up these 3, so a failed try can be repeated),
--     after 10 failed tries for it today, and beyond 60 requests an hour in total.
--
-- (Nov 2026: failed tries no longer count toward the 3 a day. If you ran an earlier version of this file, run it again.)
-- Needs report_alerts.sql (it adds pending_reports.alerted_status). Requests from you in the SQL editor, the Pis and the alert jobs are not affected (the rules apply only to the website's public
-- and signed-in roles). Paste the WHOLE file. Safe to run again. Existing rows are not checked (the new limits apply from now on).

-- ===== PART 1: contacts ====================================================================================================
alter table public.contacts add column if not exists created_at timestamptz not null default now();
create index if not exists contacts_email_time_idx on public.contacts (lower(email), created_at);
create index if not exists contacts_time_idx on public.contacts (created_at);

do $do$
declare
  v_vol text;
begin
  alter table public.contacts drop constraint if exists contacts_field_limits;
  alter table public.contacts add constraint contacts_field_limits check (
        char_length(coalesce(name, ''))           between 1 and 120
    and char_length(coalesce(email, ''))          between 3 and 254
    and email ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$'
    and char_length(coalesce(neighborhood, ''))   <= 120
    and char_length(coalesce(noise_location, '')) <= 200
    and char_length(coalesce(message, ''))        <= 4000
    and (council_district is null or council_district between 1 and 11)
  ) not valid;

  -- volunteer_interests may be a text array or JSON, depending on how the table was made
  select data_type into v_vol from information_schema.columns
   where table_schema = 'public' and table_name = 'contacts' and column_name = 'volunteer_interests';
  alter table public.contacts drop constraint if exists contacts_volunteer_limit;
  if v_vol = 'ARRAY' then
    alter table public.contacts add constraint contacts_volunteer_limit
      check (volunteer_interests is null or cardinality(volunteer_interests) <= 20) not valid;
  elsif v_vol in ('jsonb', 'json') then
    execute format('alter table public.contacts add constraint contacts_volunteer_limit check (volunteer_interests is null or (jsonb_typeof(volunteer_interests::jsonb) = %L and jsonb_array_length(volunteer_interests::jsonb) <= 20)) not valid', 'array');
  end if;

  if exists (select 1 from information_schema.columns
              where table_schema = 'public' and table_name = 'contacts' and column_name = 'form_version') then
    alter table public.contacts drop constraint if exists contacts_form_version_limit;
    alter table public.contacts add constraint contacts_form_version_limit
      check (form_version is null or char_length(form_version) <= 40) not valid;
  end if;
end
$do$;

-- Who is calling? The website's requests carry the role 'anon' (or 'authenticated'); the SQL editor, Pis' functions and jobs don't.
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

create or replace function public.contacts_guard()
returns trigger
language plpgsql
security definer                       -- so it can count rows the public key isn't allowed to read
set search_path = public, pg_temp
as $fn$
begin
  if not public._is_public_request() then
    return new;
  end if;
  new.created_at := now();
  if (select count(*) from public.contacts
       where lower(email) = lower(new.email) and created_at > now() - interval '1 hour') >= 3 then
    raise exception 'Too many messages from this address. Please try again later.' using errcode = 'P0001';
  end if;
  if (select count(*) from public.contacts where created_at > now() - interval '1 hour') >= 30 then
    raise exception 'The contact form is busy. Please try again later.' using errcode = 'P0001';
  end if;
  return new;
end
$fn$;

drop trigger if exists contacts_guard on public.contacts;
create trigger contacts_guard before insert on public.contacts
  for each row execute function public.contacts_guard();

-- ===== PART 2: 311 requests ================================================================================================
create index if not exists pending_reports_station_time_idx on public.pending_reports (station_id, created_at);

create or replace function public.pending_reports_guard()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
declare
  v_day_start timestamptz := date_trunc('day', now() at time zone 'America/Denver') at time zone 'America/Denver';
begin
  if not public._is_public_request() then
    return new;
  end if;

  -- a real, active monitor only
  if not exists (select 1 from public.stations s
                  where s.id = new.station_id and s.is_active is true
                    and coalesce(s.status, 'active') = 'active') then
    raise exception 'No active monitor with that id.' using errcode = 'P0001';
  end if;

  -- whatever was sent, a request starts the same way
  new.status         := 'pending';
  new.created_at     := now();
  new.processed_at   := null;
  new.message        := null;
  new.alerted_status := null;

  -- quietly skip the extra presses (returning null inserts nothing; the visitor still sees "Sent to the monitor")
  if exists (select 1 from public.pending_reports
              where station_id = new.station_id and status::text in ('pending', 'processing', 'submitting')) then
    return null;                                             -- one is already waiting or being filed
  end if;
  if exists (select 1 from public.pending_reports
              where station_id = new.station_id and status::text in ('completed', 'unconfirmed')
                and processed_at >= v_day_start) then
    return null;                                             -- today's report has gone in (or may have: unconfirmed)
  end if;
  if (select count(*) from public.pending_reports
       where station_id = new.station_id and created_at >= v_day_start
         and status::text not in ('failed', 'rejected')) >= 3 then
    return null;                                             -- 3 requests for this monitor today is plenty
  end if;
  if (select count(*) from public.pending_reports
       where station_id = new.station_id and created_at >= v_day_start
         and status::text in ('failed', 'rejected')) >= 10 then
    return null;                                             -- 10 failed tries today: something is wrong, stop hitting Denver's form
  end if;
  if (select count(*) from public.pending_reports where created_at > now() - interval '1 hour') >= 60 then
    return null;                                             -- an unusual flood across all monitors
  end if;
  return new;
end
$fn$;

drop trigger if exists pending_reports_guard on public.pending_reports;
create trigger pending_reports_guard before insert on public.pending_reports
  for each row execute function public.pending_reports_guard();

revoke all on function public.contacts_guard() from public, anon, authenticated;
revoke all on function public.pending_reports_guard() from public, anon, authenticated;

-- ===== CHECKS (optional, one at a time, without the leading "--") ========================================================
-- The two guards are in place:
--   select tgname from pg_trigger where tgname in ('contacts_guard', 'pending_reports_guard');
-- Try the 311 limits as the website would (nothing is filed: the whole test is rolled back). Run these four lines together:
--   begin;
--   select set_config('request.jwt.claims', '{"role":"anon"}', true); set local role anon;
--   insert into public.pending_reports (station_id) values ('meter-01'), ('meter-01'), ('meter-01');
--   reset role; select station_id, status from public.pending_reports where created_at > now() - interval '1 minute'; rollback;
--   (expected: ONE new 'pending' row for three presses, unless meter-01 already had a request waiting or filed today: then none)
-- To remove the guards:
--   drop trigger contacts_guard on public.contacts; drop trigger pending_reports_guard on public.pending_reports;
