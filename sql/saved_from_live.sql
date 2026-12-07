-- SAVED FROM LIVE: the admin list, is_admin(), events_by_hour() and wind_background_check(). These were created directly in the Supabase SQL editor
-- before the project had a sql/ folder, so no file made them. This file is an exact copy of what the live database has (taken
-- Nov 16 2026), so a rebuilt database gets the same thing.
--
-- WHAT TO RUN: the admin page asks for an authenticator code (site PR #190 to #192, Dec 1 2026). ONLY AFTER you have set the
-- authenticator up on admin.html and signed in with a code at least once, paste this whole file into the Supabase SQL editor:
-- it makes is_admin() require the code, so a stolen password alone opens nothing (inbox, maintenance log, health tab, visitors).
-- Run before that and you lock yourself out of the admin page. Safe to run again.
-- To go back (for example if you lose your phone): run the one-line version of is_admin() at the bottom of this file, then
-- remove the authenticator in Supabase > Authentication > Users and set it up again on admin.html.
-- To rebuild from scratch: run it before admin_health.sql and the other files that call is_admin().
--
--   public.admins         who may use the private admin page (one row per email). Nobody but the database's own owner and the
--                         service key can read or change it: no public or signed-in rights, row security on and no policies.
--                         Add an admin in the SQL editor:  insert into public.admins (email) values ('someone@example.com');
--   public.is_admin()     true when the signed-in user's email is on that list AND they signed in with the authenticator code (the
--                         token says aal2). Used by the inbox, the maintenance log, admin_health() and the visitors card.
--                         Never callable by the public key.
--   public.events_by_hour(station, days, tz)
--                         loud events per local hour per day (a-only, a+low-frequency, low-frequency-only) with the loudest dBA and dBC;
--                         sirens left out. Read by the heat map on the site and by lab.html. The public key may call it.

-- ===== the admin list ========================================================================================================
create table if not exists public.admins (
  email text primary key
);
alter table public.admins enable row level security;
revoke all on public.admins from anon, authenticated;

-- ===== is_admin() ============================================================================================================
create or replace function public.is_admin()
returns boolean
language sql
stable security definer
set search_path to 'public'
as $function$
  select coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
     and exists (select 1 from public.admins a where lower(a.email) = lower(coalesce(auth.jwt() ->> 'email', '')));
$function$;
revoke all on function public.is_admin() from public, anon;
grant execute on function public.is_admin() to authenticated, service_role;

-- ===== events_by_hour() ======================================================================================================
create or replace function public.events_by_hour(p_station text, p_days integer default 14, p_tz text default 'America/Denver'::text)
returns table(local_date date, hour_of_day integer, a_only bigint, a_lf bigint, lf_only bigint, max_dba real, max_dbc real)
language sql
stable
set search_path to 'public'
as $function$
  select
    (n."timestamp" at time zone p_tz)::date,
    extract(hour from (n."timestamp" at time zone p_tz))::int,
    count(*) filter (where n.event_class = 'A'),
    count(*) filter (where n.event_class = 'A_LF'),
    count(*) filter (where n.event_class = 'LF'),
    max(n.dba),
    max(n.dbc)
  from noise_logs n
  where n.station_id = p_station
    and n.event_class is not null
    and n.is_siren is not true
    and n."timestamp" >= (
          date_trunc('day', now() at time zone p_tz)
          - make_interval(days => least(greatest(p_days, 1), 90) - 1)
        ) at time zone p_tz
  group by 1, 2
  order by 1, 2
$function$;
revoke all on function public.events_by_hour(text, integer, text) from public;
grant execute on function public.events_by_hour(text, integer, text) to anon, authenticated, service_role;

-- ===== wind_background_check() (added Dec 6 2026) ============================================================================
-- A check made by hand in the SQL editor on Nov 7 2026 (see the project note "wind-rule-baseline-check"): for the quiet 1 to 4 AM
-- hours it groups hours by wind speed band and compares the quiet-level (LA90/LC90) in each band with calm hours, to see whether
-- wind alone raises the microphone's reading ("wind noise", "watch", "no wind effect"). Rain hours and gusts of 30 mph or more are
-- handled as the verdict column says. It reads noise_minute, weather_hourly and weather_aside. Not called by the site; the
-- plan is to run it again once there are 20 or more windy hours:  select * from public.wind_background_check('meter-01');
-- Not callable with the public or signed-in key (only the owner and the service key).
create or replace function public.wind_background_check(p_station text, p_days integer default 60, p_band_mph real default 2, p_min_hours integer default 6, p_from_hour integer default 1, p_to_hour integer default 4)
returns table(wind_band text, set_aside_now text, hours integer, la90_db numeric, lc90_db numeric, rise_a_db numeric, rise_c_db numeric, verdict text)
language sql
stable
set search_path to 'public'
as $function$
  with hrs as (
    select date_trunc('hour', m.minute_start) as h,
           count(*)       as minutes,
           avg(m.la90)    as la90,
           avg(m.lc90)    as lc90
    from public.noise_minute m
    where m.station_id = p_station
      and m.minute_start >= now() - make_interval(days => p_days)
      and extract(hour from m.minute_start at time zone 'America/Denver') between p_from_hour and p_to_hour
      and m.la90 is not null and m.lc90 is not null
    group by 1
  ),
  usable as (
    select hrs.h, hrs.la90, hrs.lc90, w.wind_mph, w.gust_mph
    from hrs
    join public.weather_hourly w on w.station_id = p_station and w.hour_start = hrs.h
    where hrs.minutes >= 50
      and w.wind_mph is not null
      and not exists (select 1 from public.weather_aside a
                      where a.station_id = p_station
                        and a.slot_start >= hrs.h and a.slot_start < hrs.h + interval '1 hour'
                        and a.reason like 'rain%')
  ),
  banded as (
    select u.*,
           case when coalesce(u.gust_mph, 0) >= 30 then null
                else floor(u.wind_mph / p_band_mph)::int end as band
    from usable u
  ),
  calm as (
    select percentile_cont(0.5) within group (order by la90) as a,
           percentile_cont(0.5) within group (order by lc90) as c
    from banded where band is not null and wind_mph < 4
  ),
  agg as (
    select band,
           count(*)::int as n,
           percentile_cont(0.5) within group (order by la90) as a,
           percentile_cont(0.5) within group (order by lc90) as c
    from banded group by band
  )
  select case when agg.band is null then 'gusts 30+ mph'
              else (agg.band * p_band_mph)::text || '-' || ((agg.band + 1) * p_band_mph)::text || ' mph' end,
         case when agg.band is null or agg.band * p_band_mph >= 11 then 'yes'
              when (agg.band + 1) * p_band_mph > 11 then 'partly' else 'no' end,
         agg.n,
         round(agg.a::numeric, 1),
         round(agg.c::numeric, 1),
         round((agg.a - calm.a)::numeric, 1),
         round((agg.c - calm.c)::numeric, 1),
         case when calm.c is null then 'no calm hours to compare'
              when agg.n < p_min_hours then 'too few hours'
              when agg.c - calm.c >= 3 then 'wind noise'
              when agg.c - calm.c >= 1.5 then 'watch'
              else 'no wind effect' end
  from agg cross join calm
  order by agg.band nulls last
$function$;
revoke all on function public.wind_background_check(text, integer, real, integer, integer, integer) from public, anon, authenticated;

notify pgrst, 'reload schema';

-- ===== to go back to password-only (the version before Dec 1 2026), only if you need to ======================================
-- create or replace function public.is_admin() returns boolean language sql stable security definer set search_path to 'public'
-- as $f$ select exists (select 1 from public.admins a where lower(a.email) = lower(coalesce(auth.jwt() ->> 'email', ''))); $f$;
