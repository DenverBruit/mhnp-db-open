-- NEW-CONTACT ALERT: a Telegram message when someone fills in the site's contact form.
--
-- RECOVERED FILE (Nov 14 2026). The original was run in Supabase in October and never saved. This was rebuilt from the
-- installed function (its body below is the installed one, line for line) and the job that is installed (every 5 minutes).
--
-- WHAT THE MESSAGE CONTAINS: the first five new contacts as name, council district, volunteer interests, "newsletter" and a
-- "wrote a message" flag. Never an email address, location, neighborhood or message text: those stay in the contacts table.
--
-- RUN: paste the WHOLE file after quiet_pi_alerts.sql (it uses send_alert and alert_settings). Safe to run again: it sends nothing
-- and schedules nothing. Then do the STEPS below.

-- the bookmark: contacts newer than this have not been announced. Installing starts it at "now", so old contacts are not announced.
alter table public.alert_settings add column if not exists contacts_seen_at timestamptz not null default now();

-- check_new_contacts(true) is a dry run: it returns the message it would send and sends and saves nothing
create or replace function public.check_new_contacts(p_dry_run boolean default false)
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

  select t.n, t.newest into v_n, v_newest from (
    select count(*) as n, max(c.created_at) as newest
      from public.contacts c
      where c.created_at > cfg.contacts_seen_at
  ) t;
  if v_n = 0 then
    return 'no new contacts';
  end if;

  select string_agg(x.line, E'\n' order by x.created_at) into v_lines
    from (
      select c.created_at,
             left(translate(regexp_replace(c.name, '\s+', ' ', 'g'), '<>@*_`[]', ''), 60)
             || case when c.council_district is not null then ' | District ' || c.council_district else '' end
             || case when cardinality(c.volunteer_interests) > 0 then ' | ' || left(array_to_string(c.volunteer_interests, ', '), 80) else '' end
             || case when c.newsletter then ' | newsletter' else '' end
             || case when c.message is not null and c.message <> '' then ' | wrote a message' else '' end as line
      from public.contacts c
      where c.created_at > cfg.contacts_seen_at
      order by c.created_at
      limit 5
    ) x;

  v_title := case when v_n = 1 then 'New contact on the noise site' else v_n || ' new contacts on the noise site' end;
  v_body  := v_lines
             || case when v_n > 5 then E'\n...and ' || (v_n - 5) || ' more' else '' end
             || E'\nFull details: Supabase > Table Editor > contacts.';

  if p_dry_run then
    return v_title || E'\n' || v_body;
  end if;

  v_sent := public.send_alert(v_title, v_body, true);
  if v_sent then
    update public.alert_settings set contacts_seen_at = v_newest where id = 1;
    return 'sent: ' || v_title;
  end if;
  return 'could not send (see alert_settings.last_error): ' || v_title;
end
$fn$;

-- only Supabase's own job calls this (not the website's public key)
revoke all on function public.check_new_contacts(boolean) from public, anon, authenticated;

-- ===== STEPS: one at a time, copy each statement WITHOUT the leading "--" ==================================================
-- Step 1: see what it would say right now (sends and saves nothing):
--   select public.check_new_contacts(true);
-- Step 2: schedule it every 5 minutes (an existing job of this name is replaced, same name and timing):
--   select cron.schedule('new-contact-alert', '*/5 * * * *', 'select public.check_new_contacts()');
-- Step 3: confirm:
--   select jobname, schedule, command, active from cron.job where jobname = 'new-contact-alert';
