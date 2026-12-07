-- NIGHT BASELINE: an automatic drift check on each monitor's quiet nighttime level (Dec 6 2026).
--
-- WHAT TO RUN, AND IN WHAT ORDER: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again.
-- Run it AFTER noise_daily.sql (noise_minute), weather_flags.sql (weather_hourly), data_alerts.sql (data_alert_state) and
-- quiet_pi_alerts.sql (send_alert). Then paste admin_health.sql (it now includes the baseline in the System health tab),
-- then the website change (admin.html), then whats_installed.sql. Order: database, then meters (nothing changes there), then website.
-- The last lines fill in the nights already recorded and schedule the daily job.
--
-- WHY: the freshness alerts say a monitor has stopped sending. Nothing said a monitor was still sending but reading differently
-- (a damaged membrane, a blocked port, a sensor going bad). The quiet part of the night is the steadiest thing the monitors hear,
-- so a lasting shift in it is the cheapest early sign that something changed.
--
-- WHAT IT MEASURES: for each Denver night, the window 1 AM to 4 AM, minutes with at least 50 seconds of data: the MEDIAN of the
-- per-minute LA90 (dBA) and LC90 (dBC), plus the 10th percentile of the per-minute LAeq. Nights with under 120 good minutes (of
-- 180) are not recorded. A night is "calm" when the three hours had weather data and no wind of 8 mph or more, no gust of 20 mph
-- or more and no rain; only calm nights are compared. (This is stricter than the site's wind/rain set-aside, on purpose: the
-- quiet level is where wind shows up first. Missing weather counts as not calm, so a weather outage cannot make a bad night look
-- normal; the data-freshness alert already reports the outage.)
--
-- THE CHECK: the average of the last 7 calm nights (at least 4, within the last 14 days) against the average of
-- every calm night before them (at least 14; the reference grows as the monitor collects data, with no upper limit), for LA90 and LC90 separately.
--     ok        both shifts under 2.5 dB
--     watch     either shift 2.5 dB or more
--     flag      either shift 3.5 dB or more, OR the last 3 calm nights are each 5 dB or more away from the earlier average in the same
--               direction (a sudden step, caught before a week has passed)
--     building  not enough calm nights yet (a new monitor starts here)
--     stale     the newest recorded night is over 3 days old (the freshness alerts cover a silent monitor)
-- WHERE THE LIMITS CAME FROM: meter-01's nights, Oct 26 to Dec 6 2026 (42 nights): the night-to-night spread is about 2.3 dB, so a
-- 7-night average is good to about 1 dB, and every 7-night shift measured against the weeks before it stayed within -2.3 to +1.8 dB.
-- So 2.5 is just outside what a normal month showed, and 3.5 is about three times the usual wobble. Only six weeks of one street
-- backed this: look again after a few months and after the colder and warmer seasons, and change the numbers in
-- night_baseline_report() if they flag too often or too rarely.
--
-- KEEPING THE REFERENCE HONEST: while a monitor is on "watch" or "flag", the nights since the shift began are held OUT of its
-- reference (night_baseline_state.frozen_before), so a problem nobody acts on cannot slowly become the new normal and fade away.
-- It unfreezes by itself when the level recovers (status ok). If the change is real and permanent (a sensor swap, a street change)
-- accept it deliberately: accept_night_baseline('meter-01', 'note') (the button on the admin card) restarts that monitor's
-- reference from its recent calm nights and logs who, when and why in night_baseline_accepts. The monitor then shows "collecting
-- data" until it has 14 calm nights of the new level.
--
-- WHAT IT CANNOT TELL YOU: a shift can come from the sensor, from traffic or from the street (road work, a new signal, a closure).
-- It says "look", not "the sensor drifted". Settle it with a one-hour side-by-side against the REED (the usual calibration check) or,
-- with several monitors, by seeing whether the others moved too. The new sensors (and any sensor swap) start a new series: run old
-- and new side by side first, as planned.
--
-- WHAT IT SENDS: one Telegram message when a monitor first reaches "flag", a reminder every 3 days while it stays there, and a
-- message when it is back within range (a silent reset when the new level is accepted). "watch" is shown on the admin page only. Nothing here changes a meter or any reading.
--
-- What this creates
--   * public.night_baseline: one small row per monitor per night, kept (a year of it is a few hundred rows). Private: only the secret
--     key and the SECURITY DEFINER functions below can touch it.
--   * public.night_baseline_state (private; whether a monitor's reference is held, and where it starts) and
--     public.night_baseline_accepts (private; the log of accepted changes).
--   * public.accept_night_baseline(monitor, note): admins only (is_admin()); called by the admin card's button.
--   * public.refresh_night_baseline(days): works out the nights (default the last 3 Denver days; only nights whose 1-4 AM is over).
--   * public.night_baseline_report(): ONE read-only answer, per monitor, with the status, the numbers and the last 42 nights.
--     admin_health() includes it as night_baseline.
--   * public.check_night_baseline_alerts(dry_run) and public.night_baseline_daily(): the Telegram part and the daily job
--     ('night-baseline', 12:53 UTC = 5:53 AM Denver in winter, 6:53 AM in summer, after the window has closed).

-- ===== PART 1: the table ===================================================================================================
create table if not exists public.night_baseline (
  station_id  text        not null,
  night       date        not null,                 -- the Denver date of the morning; the window is that date's 1 AM to 4 AM
  minutes     smallint    not null,                 -- good minutes in the window (of 180)
  la90        real,                                 -- median of the per-minute LA90, dBA
  lc90        real,                                 -- median of the per-minute LC90, dBC
  laeq_p10    real,                                 -- 10th percentile of the per-minute LAeq, dBA
  calm        boolean     not null,                 -- weather data present, wind under 8 mph, gusts under 20 mph, no rain
  wind_max    real,
  gust_max    real,
  precip_mm   real,
  updated_at  timestamptz not null default now(),
  primary key (station_id, night)
);
comment on table public.night_baseline is 'One row per monitor per Denver night: the quiet 1-4 AM level, for the automatic drift check (night_baseline.sql). Private.';

alter table public.night_baseline enable row level security;
select public.grant_api_access('public.night_baseline');             -- private: only the secret key by default
revoke all on public.night_baseline from anon, authenticated, public;

-- Whether a monitor's reference is held (frozen_before: only calm nights before this date count) and where it starts (ref_from:
-- after an accepted change, only nights from this date on count). Written by the daily job and by accept_night_baseline().
create table if not exists public.night_baseline_state (
  station_id    text primary key,
  frozen_before date,
  frozen_at     timestamptz,
  ref_from      date,
  updated_at    timestamptz not null default now()
);
comment on table public.night_baseline_state is 'Per monitor: is the drift check''s reference held (frozen_before) and where does it start (ref_from). Private. night_baseline.sql.';
alter table public.night_baseline_state enable row level security;
select public.grant_api_access('public.night_baseline_state');
revoke all on public.night_baseline_state from anon, authenticated, public;

-- The log of accepted changes: who, when, from which night the new reference starts, and why.
create table if not exists public.night_baseline_accepts (
  id          bigint generated always as identity primary key,
  station_id  text        not null,
  accepted_at timestamptz not null default now(),
  ref_from    date        not null,
  note        text,
  accepted_by text
);
comment on table public.night_baseline_accepts is 'Log of accepted changes to a monitor''s quiet-night baseline (sensor swap, real street change). Private. night_baseline.sql.';
alter table public.night_baseline_accepts enable row level security;
select public.grant_api_access('public.night_baseline_accepts');
revoke all on public.night_baseline_accepts from anon, authenticated, public;

-- ===== PART 2: work out the nights =========================================================================================
create or replace function public.refresh_night_baseline(p_days integer default 3)
returns integer
language plpgsql security definer
set search_path = public, pg_temp
as $fn$
declare
  v_today date := (now() at time zone 'America/Denver')::date;
  v_rows  integer;
begin
  p_days := least(greatest(coalesce(p_days, 3), 1), 400);

  with nights as (                                         -- finished nights only: the 1-4 AM window must be over
    select g::date as night
      from generate_series((v_today - p_days)::timestamp, v_today::timestamp, interval '1 day') g
     where ((g::date + time '04:00') at time zone 'America/Denver') <= now()
  ), agg as (
    select m.station_id, n.night, count(*) as k,
           percentile_cont(0.5) within group (order by m.la90) as a,
           percentile_cont(0.5) within group (order by m.lc90) as c,
           percentile_cont(0.1) within group (order by m.laeq) as p10
      from nights n
      join public.noise_minute m
        on m.minute_start >= ((n.night + time '01:00') at time zone 'America/Denver')
       and m.minute_start <  ((n.night + time '04:00') at time zone 'America/Denver')
     where m.seconds >= 50 and m.laeq > 0
       and exists (select 1 from public.stations s where s.id = m.station_id and coalesce(s.is_active, true))   -- hidden test stations are left out
     group by m.station_id, n.night
    having count(*) >= 120
  ), wx as (
    select a.station_id, a.night, a.k, a.a, a.c, a.p10,
           count(w.hour_start)                    as wh,
           coalesce(max(w.wind_mph), 0)           as wind,
           coalesce(max(w.gust_mph), 0)           as gust,
           coalesce(sum(w.precip_mm), 0)          as rain
      from agg a
      left join public.weather_hourly w
        on w.station_id = a.station_id
       and w.hour_start >= ((a.night + time '01:00') at time zone 'America/Denver')
       and w.hour_start <  ((a.night + time '04:00') at time zone 'America/Denver')
     group by a.station_id, a.night, a.k, a.a, a.c, a.p10
  )
  insert into public.night_baseline as nb (station_id, night, minutes, la90, lc90, laeq_p10, calm, wind_max, gust_max, precip_mm, updated_at)
  select station_id, night, k::smallint, a::real, c::real, p10::real,
         (wh >= 3 and wind < 8 and gust < 20 and rain = 0), wind::real, gust::real, rain::real, now()
    from wx
  on conflict (station_id, night) do update
     set minutes = excluded.minutes, la90 = excluded.la90, lc90 = excluded.lc90, laeq_p10 = excluded.laeq_p10,
         calm = excluded.calm, wind_max = excluded.wind_max, gust_max = excluded.gust_max, precip_mm = excluded.precip_mm,
         updated_at = now();
  get diagnostics v_rows = row_count;

  delete from public.night_baseline where night < v_today - 400;
  return v_rows;
end
$fn$;
revoke all on function public.refresh_night_baseline(integer) from public, anon, authenticated;
grant execute on function public.refresh_night_baseline(integer) to service_role;

-- ===== PART 3: the report (status per monitor) =============================================================================
-- Thresholds live here, in one place: watch 2.5 dB, flag 3.5 dB, sudden step 5 dB on each of the last 3 calm nights.
create or replace function public.night_baseline_report()
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $fn$
declare
  v_today date := (now() at time zone 'America/Denver')::date;
  v_out   jsonb;
begin
  with rec as (                                            -- the newest calm nights in the last 14 days
    select b.station_id, b.night, b.la90, b.lc90,
           row_number() over (partition by b.station_id order by b.night desc) as rn
      from public.night_baseline b
     where b.calm and b.night >= v_today - 14 and b.la90 is not null and b.lc90 is not null
  ), rec7 as (select * from rec where rn <= 7),
  first_recent as (select station_id, min(night) as n0 from rec7 group by station_id),
  ref as (                                                 -- every calm night before them (a growing average), held at frozen_before and starting at ref_from
    select b.station_id, count(*) as n, avg(b.la90) as a, avg(b.lc90) as c, stddev_samp(b.la90) as sd_a
      from public.night_baseline b
      join first_recent f on f.station_id = b.station_id
      left join public.night_baseline_state ns on ns.station_id = b.station_id
     where b.calm and b.night < least(f.n0, coalesce(ns.frozen_before, f.n0)) and b.night >= coalesce(ns.ref_from, date '2000-01-01')
       and b.la90 is not null and b.lc90 is not null
     group by b.station_id
  ), recs as (
    select station_id, count(*) as n, avg(la90) as a, avg(lc90) as c, max(night) as last_calm from rec7 group by station_id
  ), step as (                                             -- the last 3 calm nights, each far from the earlier average the same way
    select r.station_id,
           (count(*) filter (where r.rn <= 3 and r.la90 - f.a >= 5) = 3 or count(*) filter (where r.rn <= 3 and r.lc90 - f.c >= 5) = 3
            or count(*) filter (where r.rn <= 3 and r.la90 - f.a <= -5) = 3 or count(*) filter (where r.rn <= 3 and r.lc90 - f.c <= -5) = 3) as sudden
      from rec r join ref f on f.station_id = r.station_id
     group by r.station_id
  ), recfrom as (select station_id, min(night) as recent_from from rec7 group by station_id
  ), last_night as (select station_id, max(night) as last_night, count(*) as nights_all from public.night_baseline group by station_id),
  calc as (
    select l.station_id, l.last_night, coalesce(rs.n, 0) as n_recent, coalesce(f.n, 0) as n_ref,
           rs.a as rec_a, rs.c as rec_c, f.a as ref_a, f.c as ref_c, f.sd_a as ref_sd,
           rs.a - f.a as d_a, rs.c - f.c as d_c, coalesce(s.sudden, false) as sudden,
           rf.recent_from, ns.frozen_before, ns.ref_from
      from last_night l
      join public.stations st on st.id = l.station_id and coalesce(st.is_active, true)
      left join recs rs on rs.station_id = l.station_id
      left join ref f   on f.station_id = l.station_id
      left join step s  on s.station_id = l.station_id
      left join recfrom rf on rf.station_id = l.station_id
      left join public.night_baseline_state ns on ns.station_id = l.station_id
  ), judged as (
    select c.*,
           case when c.last_night < v_today - 3 then 'stale'
                when c.n_recent < 4 or c.n_ref < 14 then 'building'
                when greatest(abs(c.d_a), abs(c.d_c)) >= 3.5 or c.sudden then 'flag'
                when greatest(abs(c.d_a), abs(c.d_c)) >= 2.5 then 'watch'
                else 'ok' end as status
      from calc c
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'station_id', j.station_id,
           'status',     j.status,
           'last_night', j.last_night,
           'nights_recent', j.n_recent,
           'nights_ref',    j.n_ref,
           'recent_la90', round(j.rec_a::numeric, 1), 'ref_la90', round(j.ref_a::numeric, 1), 'delta_la90', round(j.d_a::numeric, 1),
           'recent_lc90', round(j.rec_c::numeric, 1), 'ref_lc90', round(j.ref_c::numeric, 1), 'delta_lc90', round(j.d_c::numeric, 1),
           'ref_spread_la90', round(j.ref_sd::numeric, 1),
           'sudden',     j.sudden,
           'recent_from', j.recent_from,
           'frozen',      j.frozen_before is not null,
           'frozen_before', j.frozen_before,
           'ref_from',    j.ref_from,
           'accepts', (select coalesce(jsonb_agg(jsonb_build_object('at', a.accepted_at, 'note', a.note, 'by', a.accepted_by) order by a.accepted_at desc), '[]'::jsonb)
                         from (select * from public.night_baseline_accepts x where x.station_id = j.station_id order by x.accepted_at desc limit 3) a),
           'detail',     case j.status
             when 'building' then 'Collecting calm nights: has ' || j.n_recent || ' recent and ' || j.n_ref || ' earlier (needs at least 4 and 14).'
                                  || case when j.ref_from is not null then ' The baseline was restarted from ' || to_char(j.ref_from, 'Mon DD') || '.' else '' end
             when 'stale'    then 'No quiet-night data since ' || to_char(j.last_night, 'Mon DD') || '.'
             when 'ok'       then 'Quiet-night level is steady: ' || to_char(j.d_a, 'FMS0.0') || ' dBA and ' || to_char(j.d_c, 'FMS0.0') || ' dBC against its average since the start.'
             else 'Quiet-night level has shifted: ' || to_char(j.d_a, 'FMS0.0') || ' dBA (LA90) and ' || to_char(j.d_c, 'FMS0.0') || ' dBC (LC90) over the last '
                  || j.n_recent || ' calm nights against the ' || j.n_ref || ' before.'
                  || case when j.sudden then ' The last 3 calm nights each moved 5 dB or more the same way.' else '' end
                  || ' The comparison is held at the earlier level until it recovers or you accept the new level.'
           end,
           'series', (select coalesce(jsonb_agg(jsonb_build_array(b.night, round(b.la90::numeric, 1), round(b.lc90::numeric, 1), b.calm) order by b.night), '[]'::jsonb)
                        from (select * from public.night_baseline x where x.station_id = j.station_id and x.night >= v_today - 42) b)
         ) order by j.station_id), '[]'::jsonb)
    into v_out
    from judged j;
  return v_out;
end
$fn$;
revoke all on function public.night_baseline_report() from public, anon, authenticated;
grant execute on function public.night_baseline_report() to service_role;     -- admin_health() (SECURITY DEFINER) calls it; the public key never can

-- ===== PART 4: the Telegram part and the daily job =========================================================================
-- State is kept in data_alert_state (feed 'night baseline <monitor>'): 'flag' while it is flagged, 'ok' after it recovers.
create or replace function public.check_night_baseline_alerts(p_dry_run boolean default false)
returns integer
language plpgsql security definer
set search_path = public, pg_temp
as $fn$
declare
  r       jsonb;
  v_feed  text;
  v_old   text;
  v_at    timestamptz;
  v_sent  boolean;
  v_n     integer := 0;
  v_title text;
  v_body  text;
begin
  for r in select * from jsonb_array_elements(public.night_baseline_report()) loop
    v_feed := 'night baseline ' || (r ->> 'station_id');
    select s.state, s.alerted_at into v_old, v_at from public.data_alert_state s where s.feed = v_feed;
    v_old := coalesce(v_old, 'ok');

    if (r ->> 'status') = 'flag' then
      continue when v_old = 'flag' and v_at is not null and v_at >= now() - interval '3 days';       -- already told; a reminder every 3 days
      v_title := (r ->> 'station_id') || ': quiet-night level has shifted' || case when v_old = 'flag' then ' (still)' else '' end;
      v_body  := (r ->> 'detail') || ' That can be the sensor (membrane, port, windscreen), traffic or the street. Check the readings against the REED before concluding it drifted.';
    elsif v_old = 'flag' and (r ->> 'status') = 'watch' then
      continue;                                                                                      -- partly recovered: stay quiet, still counted as flagged
    elsif v_old = 'flag' and (r ->> 'status') = 'building' then
      if not p_dry_run then update public.data_alert_state set state = 'ok', alerted_at = null where feed = v_feed; end if;
      continue;                                                                                      -- the new level was accepted: no message
    elsif v_old = 'flag' and (r ->> 'status') = 'ok' then
      v_title := (r ->> 'station_id') || ': quiet-night level is back within range';
      v_body  := (r ->> 'detail');
    else
      continue;                                                                                      -- ok / watch / building / stale (or still flagged while stale) and nothing to report
    end if;

    if p_dry_run then
      raise notice '% - %', v_title, v_body;
      v_n := v_n + 1;
      continue;
    end if;

    v_sent := public.send_alert(v_title, v_body, false);
    if v_sent is distinct from false then                  -- if the message could not be handed over, try again next time
      insert into public.data_alert_state as s (feed, state, alerted_at)
      values (v_feed, case when (r ->> 'status') = 'flag' then 'flag' else 'ok' end, case when (r ->> 'status') = 'flag' then now() end)
      on conflict (feed) do update set state = excluded.state, alerted_at = excluded.alerted_at;
      v_n := v_n + 1;
    end if;
  end loop;
  return v_n;
end
$fn$;
revoke all on function public.check_night_baseline_alerts(boolean) from public, anon, authenticated;
grant execute on function public.check_night_baseline_alerts(boolean) to service_role;

-- Hold or release each monitor's reference. On the first night a monitor is "watch" or "flag", the nights from the start of the shifted
-- stretch on are held out of its reference; when it is "ok" again, the hold is released. Returns how many monitors changed.
create or replace function public.update_night_baseline_state()
returns integer
language plpgsql security definer
set search_path = public, pg_temp
as $fn$
declare
  r jsonb;
  v_n integer := 0;
begin
  for r in select * from jsonb_array_elements(public.night_baseline_report()) loop
    if (r ->> 'status') in ('watch', 'flag') and not coalesce((r ->> 'frozen')::boolean, false) and (r ->> 'recent_from') is not null then
      insert into public.night_baseline_state as ns (station_id, frozen_before, frozen_at)
      values (r ->> 'station_id', (r ->> 'recent_from')::date, now())
      on conflict (station_id) do update set frozen_before = excluded.frozen_before, frozen_at = excluded.frozen_at, updated_at = now();
      v_n := v_n + 1;
    elsif (r ->> 'status') = 'ok' and coalesce((r ->> 'frozen')::boolean, false) then
      update public.night_baseline_state set frozen_before = null, frozen_at = null, updated_at = now() where station_id = r ->> 'station_id';
      v_n := v_n + 1;
    end if;
  end loop;
  return v_n;
end
$fn$;
revoke all on function public.update_night_baseline_state() from public, anon, authenticated;
grant execute on function public.update_night_baseline_state() to service_role;

-- Accept a new level for a monitor (the admin card's button): the reference restarts from its newest 7 calm nights, the hold is
-- released, the change is logged, and a standing "shifted" alert is closed without a message. Admins only.
create or replace function public.accept_night_baseline(p_station text, p_note text default null)
returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $fn$
declare
  v_today date := (now() at time zone 'America/Denver')::date;
  v_from  date;
begin
  if not public.is_admin() then
    raise exception 'admins only' using errcode = '42501';
  end if;
  select min(x.night) into v_from
    from (select b.night from public.night_baseline b
           where b.station_id = p_station and b.calm and b.la90 is not null and b.lc90 is not null and b.night >= v_today - 14
           order by b.night desc limit 7) x;
  if v_from is null then
    raise exception 'no calm nights in the last 14 days for %', p_station;
  end if;
  insert into public.night_baseline_state as ns (station_id, frozen_before, frozen_at, ref_from)
  values (p_station, null, null, v_from)
  on conflict (station_id) do update set frozen_before = null, frozen_at = null, ref_from = excluded.ref_from, updated_at = now();
  insert into public.night_baseline_accepts (station_id, ref_from, note, accepted_by)
  values (p_station, v_from, nullif(left(trim(coalesce(p_note, '')), 500), ''), coalesce(auth.jwt() ->> 'email', 'admin'));
  update public.data_alert_state set state = 'ok', alerted_at = null where feed = 'night baseline ' || p_station;
  return jsonb_build_object('station_id', p_station, 'ref_from', v_from);
end
$fn$;
revoke all on function public.accept_night_baseline(text, text) from public, anon;
grant execute on function public.accept_night_baseline(text, text) to authenticated, service_role;

-- What the daily job runs: work out the last 3 nights, hold or release references, then send any alert. Returns how many messages were sent.
create or replace function public.night_baseline_daily()
returns integer
language plpgsql security definer
set search_path = public, pg_temp
as $fn$
begin
  perform public.refresh_night_baseline(3);
  perform public.update_night_baseline_state();
  return public.check_night_baseline_alerts();
end
$fn$;
revoke all on function public.night_baseline_daily() from public, anon, authenticated;
grant execute on function public.night_baseline_daily() to service_role;

-- the daily job (replaced if it exists, so re-running this file keeps one)
select cron.unschedule(jobid) from cron.job where jobname = 'night-baseline';
select cron.schedule('night-baseline', '53 12 * * *', 'select public.night_baseline_daily()');

-- ===== PART 5: fill in the nights already recorded, then look ==============================================================
select public.refresh_night_baseline(60);                  -- noise_minute goes back to Oct 26 2026
-- Check (read-only), in the SQL editor:
--   select jsonb_pretty(public.night_baseline_report());                -- status per monitor
--   select public.check_night_baseline_alerts(true);                    -- dry run: NOTICEs say what would be sent, nothing is sent
