COUNT_Q = """select count(*) as n, max(c.created_at) as newest
      from public.contacts c
      where c.created_at > cfg.contacts_seen_at"""

LINES_Q = r"""select string_agg(x.line, E'\n' order by x.created_at) into v_lines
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
    ) x;"""

FILE = r"""-- NEW-CONTACT ALERT: sends you a message (through the channel you set up in quiet_pi_alerts.sql) when someone fills in the contact form.
-- Run quiet_pi_alerts.sql first: this file uses its settings table and its sender. You can paste this WHOLE file and run it once. It only
-- creates things and sends nothing. Steps 1 to 3 below are commented-out statements to run one at a time.
--
-- How it works: every 5 minutes it looks for contacts newer than the last one it announced. If there are any, you get ONE message that lists
-- up to five of them, so a burst of sign-ups, or a bot spamming the form, is one message and not fifty. If a message cannot be sent (alerts
-- paused, Telegram down) nothing is marked as announced, so the next check sends it.
--
-- What the message contains: name, council district, what they offered to help with, whether they joined the newsletter, and whether they
-- wrote a message. It deliberately leaves out their email, phone, location and message text, because chat apps are not the place for
-- other people's contact details. The full entry is in Supabase: Table Editor > contacts. Names are cleaned of characters that could ping
-- people or format the message in Slack, Discord or Telegram.

-- ===== PART 1: a bookmark ====================================================================================================
-- The time of the newest contact already announced. A new column starts at "now", so installing this does NOT announce old contacts.
alter table public.alert_settings add column if not exists contacts_seen_at timestamptz not null default now();

-- ===== PART 2: the check =====================================================================================================
-- check_new_contacts(true) is a dry run: it shows the message it would send and changes nothing.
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
    {{COUNT_Q}}
  ) t;
  if v_n = 0 then
    return 'no new contacts';
  end if;

  {{LINES_Q}}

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

-- The public key must not be able to run this through the REST API.
revoke all on function public.check_new_contacts(boolean) from public, anon, authenticated;

-- ===== STEPS: run these one at a time, in a fresh editor tab each time. Copy a statement WITHOUT the leading "--". ====================
-- Step 1: try it on a real submission. Fill in the contact form on your site, then (within a few seconds is fine):
--   select public.check_new_contacts(true);        -- the dry run: shows the message it would send
--   select public.check_new_contacts();            -- sends it, and moves the bookmark
-- No submission handy? Move the bookmark back and the dry run will show contacts you already have (the real run would announce them):
--   update public.alert_settings set contacts_seen_at = now() - interval '30 days' where id = 1;
--   select public.check_new_contacts(true);
--   (put it back afterwards with: update public.alert_settings set contacts_seen_at = now() where id = 1;)
-- Step 2: make it run by itself every 5 minutes (pg_cron is already on):
--   select cron.schedule('new-contact-alert', '*/5 * * * *', 'select public.check_new_contacts()');
-- Step 3: to stop it later:  select cron.unschedule('new-contact-alert');   To pause every alert at once: update public.alert_settings set enabled = false where id = 1;
"""
FILE = FILE.replace("{{COUNT_Q}}", COUNT_Q).replace("{{LINES_Q}}", LINES_Q)
open("/MHNP/src/new_contact_alert.sql", "w").write(FILE)
open("/MHNP/tests/sql/contact_alert/stmts.py", "w").write(f"COUNT_Q = {COUNT_Q!r}\nLINES_Q = {LINES_Q!r}\n")
print(len(FILE), "characters written")
