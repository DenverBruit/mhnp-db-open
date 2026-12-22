-- SPEEDUP: precomputed weather set-asides and peak shares, so public requests stay well under Supabase's 3-second limit.
--
-- WHY: Supabase stops any public (anon) request after 3 seconds. Measured Oct 30 2026 with ONE monitor:
--   public_summary(14) 2.76 s and audio_group_counts 2.73 s: each checked the weather for every event, and since
--   weather_15min.sql that check runs several lookups (wind hour, 15-minute rain either side, hourly fallback, rain heard).
--   peak_energy_share(14) 0.84 s: it reads every minute's histogram. With more monitors these would all time out and the
--   cards would quietly disappear.
-- WHAT IT DOES (same answers, from small precomputed tables):
--   weather_aside             one row per set-aside 15-minute slot (station, slot, reason), refreshed every hour for the last
--                             3 days by the new 'weather-aside' job (12 past the hour, after weather-collect), backfilled once.
--   in_weather_set_aside()    now one indexed lookup in weather_aside (every count on the site uses it).
--   weather_set_aside_slots() and the weather_flags view read weather_aside too.
--   peak_share_cache          peak_energy_share(14) for every monitor, refreshed every hour by the same job;
--                             peak_energy_share() returns the cached rows when they are under 2 hours old, else computes.
-- The rule itself is unchanged: weather_slot_reason() still decides, the table just remembers its answers.
-- A slot from the last hour is judged when the job runs (the current hour's weather only arrives after it ends anyway).
--
-- NEEDS: weather_15min.sql and peak_share.sql. Safe to run again.
-- INSTALLED Oct 30 2026 (applied directly, with the backfill and the weather-aside job). Afterwards, same answers
-- (639 of 5,724 set aside; night reach 99.1 dBA, 145 events) and public_summary 2.76 s -> 0.36 s, audio counts 2.73 -> 0.33 s;
-- then PART 2 (same day): 0.36 s -> 0.03 s and 0.33 s -> 0.01 s, so they stay well under the limit with 11 monitors.
-- The data-freshness alert (data_alerts.sql) now also warns if the weather-aside job stops.

-- ===== the set-aside slots, remembered =====================================================================================
create table if not exists public.weather_aside (
  station_id  text        not null,
  slot_start  timestamptz not null,
  reason      text        not null,              -- 'wind', 'rain', 'rain (heard)' or 'meter test'
  primary key (station_id, slot_start)
);
comment on table public.weather_aside is 'Every 15-minute slot set aside for wind or rain, as decided by weather_slot_reason(). Filled by weather_aside_refresh().';
alter table public.weather_aside enable row level security;
drop policy if exists "public can read weather aside" on public.weather_aside;
create policy "public can read weather aside" on public.weather_aside for select to anon, authenticated using (true);
revoke all on public.weather_aside from anon, authenticated;
grant select on public.weather_aside to anon, authenticated;

-- Re-judges every 15-minute slot from p_from to p_to for every monitor that has weather or minute data. Returns slots set aside.
create or replace function public.weather_aside_refresh(p_from timestamptz, p_to timestamptz default now())
returns integer
language plpgsql
set search_path = public
as $fn$
declare
  n integer;
  v_from timestamptz := public.weather_slot_of(greatest(p_from, now() - interval '400 days'));
  v_to   timestamptz := public.weather_slot_of(least(p_to, now()));
begin
  delete from public.weather_aside where slot_start >= v_from and slot_start <= v_to;
  insert into public.weather_aside (station_id, slot_start, reason)
  select st.station_id, s.slot_start, r.reason
  from (select distinct station_id from public.weather_hourly where hour_start >= v_from - interval '1 hour'
        union
        select distinct station_id from public.weather_acoustic where slot_start >= v_from) st
  cross join generate_series(v_from, v_to, interval '15 minutes') as s(slot_start)
  cross join lateral (select public.weather_slot_reason(st.station_id, s.slot_start) as reason) r
  where r.reason is not null
  on conflict (station_id, slot_start) do update set reason = excluded.reason;
  get diagnostics n = row_count;
  return n;
end
$fn$;
revoke all on function public.weather_aside_refresh(timestamptz, timestamptz) from public, anon, authenticated;

-- the test every count uses: one lookup
create or replace function public.in_weather_set_aside(p_station text, p_ts timestamptz)
returns boolean
language sql
stable
security invoker
set search_path = public
as $$
  select exists (select 1 from public.weather_aside a
                 where a.station_id = p_station and a.slot_start = public.weather_slot_of(p_ts))
$$;
grant execute on function public.in_weather_set_aside(text, timestamptz) to anon, authenticated;

create or replace function public.weather_set_aside_slots(p_station text, p_from timestamptz, p_to timestamptz)
returns table (slot_start timestamptz, reason text)
language sql
stable
security invoker
set search_path = public
as $$
  select a.slot_start, a.reason from public.weather_aside a
  where a.station_id = p_station and a.slot_start >= public.weather_slot_of(p_from) and a.slot_start <= p_to
  order by 1
$$;
grant execute on function public.weather_set_aside_slots(text, timestamptz, timestamptz) to anon, authenticated;

create or replace view public.weather_flags with (security_invoker = true) as
  select h.station_id, h.hour_start, h.wind_mph, h.gust_mph, h.precip_mm,
         exists (select 1 from public.weather_aside a
                 where a.station_id = h.station_id and a.slot_start >= h.hour_start and a.slot_start < h.hour_start + interval '1 hour') as set_aside
  from public.weather_hourly h;
revoke all on public.weather_flags from anon, authenticated;
grant select on public.weather_flags to anon, authenticated;

-- ===== peak share, cached ==================================================================================================
create table if not exists public.peak_share_cache (
  p_days int not null,
  station_id text not null,
  days real, laeq real, lceq real,
  a85_min_per_day real, a85_share real, c85_min_per_day real, c85_share real, c90_min_per_day real, c90_share real,
  computed_at timestamptz not null default now(),
  primary key (p_days, station_id)
);
alter table public.peak_share_cache enable row level security;
drop policy if exists "public can read peak share cache" on public.peak_share_cache;
create policy "public can read peak share cache" on public.peak_share_cache for select to anon, authenticated using (true);
revoke all on public.peak_share_cache from anon, authenticated;
grant select on public.peak_share_cache to anon, authenticated;

-- the original calculation, renamed (body as in peak_share.sql)
do $do$
begin
  if to_regprocedure('public.peak_energy_share_compute(integer,text)') is null
     and to_regprocedure('public.peak_energy_share(integer,text)') is not null then
    alter function public.peak_energy_share(int, text) rename to peak_energy_share_compute;
  end if;
end
$do$;
revoke all on function public.peak_energy_share_compute(int, text) from public;
grant execute on function public.peak_energy_share_compute(int, text) to anon, authenticated;   -- the fallback runs as the caller

create or replace function public.peak_energy_share(p_days int default 14, p_station text default null)
returns table (station_id text, days real, laeq real, lceq real,
               a85_min_per_day real, a85_share real,
               c85_min_per_day real, c85_share real,
               c90_min_per_day real, c90_share real)
language plpgsql
stable
security invoker          -- the cache when fresh; otherwise the full calculation, on the same public data as before
set search_path = public
as $fn$
begin
  if exists (select 1 from public.peak_share_cache c where c.p_days = coalesce(peak_energy_share.p_days, 14)
             and c.computed_at > now() - interval '2 hours') then
    return query
      select c.station_id, c.days, c.laeq, c.lceq, c.a85_min_per_day, c.a85_share, c.c85_min_per_day, c.c85_share,
             c.c90_min_per_day, c.c90_share
      from public.peak_share_cache c
      where c.p_days = coalesce(peak_energy_share.p_days, 14)
        and (peak_energy_share.p_station is null or c.station_id = peak_energy_share.p_station)
      order by 1;
  else
    return query select * from public.peak_energy_share_compute(p_days, p_station);
  end if;
end
$fn$;
revoke all on function public.peak_energy_share(int, text) from public;
grant execute on function public.peak_energy_share(int, text) to anon, authenticated;

create or replace function public.peak_share_refresh(p_days int default 14)
returns integer
language plpgsql
set search_path = public
as $fn$
declare n integer;
begin
  delete from public.peak_share_cache where peak_share_cache.p_days = peak_share_refresh.p_days;
  insert into public.peak_share_cache (p_days, station_id, days, laeq, lceq, a85_min_per_day, a85_share,
                                       c85_min_per_day, c85_share, c90_min_per_day, c90_share, computed_at)
  select peak_share_refresh.p_days, x.*, now() from public.peak_energy_share_compute(peak_share_refresh.p_days, null) x;
  get diagnostics n = row_count;
  return n;
end
$fn$;
revoke all on function public.peak_share_refresh(int) from public, anon, authenticated;

-- ===== the hourly job ======================================================================================================
create or replace function public.speedup_refresh()
returns text
language plpgsql
set search_path = public
as $fn$
declare a integer; p integer;
begin
  a := public.weather_aside_refresh(now() - interval '3 days', now());
  p := public.peak_share_refresh(14);
  return format('weather set-asides: %s slots in the last 3 days; peak share: %s monitors', a, p);
end
$fn$;
revoke all on function public.speedup_refresh() from public, anon, authenticated;

-- ===== PART 2 (added Oct 30 2026): the two site-wide counts look up all events at once =====================================
-- public_summary and audio_group_counts count every loud event on every monitor, so their time grows with the number of
-- monitors. Calling in_weather_set_aside() once per event cost about 60 microseconds each (0.35 s with one monitor; about
-- 3.8 s, past the 3-second limit, with 11 monitors as busy as Federal). Looking the slots up in weather_aside directly lets
-- the database do it in one pass: 27 ms and 12 ms, same answers. Same rule; only the lookup changed.
-- NOTE: running edge_snapshot.sql or weather_counts.sql again would put back the slower versions. whats_installed() checks
-- for this (entry 32), so run this file again afterwards.
create or replace function public.audio_group_counts(p_station text default null, p_days integer default 30)
returns table (audio_group text, a_only bigint, a_lf bigint, lf_only bigint)
language sql
stable
set search_path = public
as $function$
  select
    coalesce(n.audio_group, 'unlabeled'),
    count(*) filter (where n.event_class = 'A'),
    count(*) filter (where n.event_class = 'A_LF'),
    count(*) filter (where n.event_class = 'LF')
  from noise_logs n
  where n.event_class is not null
    and n.is_siren is not true
    and (p_station is null or n.station_id = p_station)
    and n."timestamp" >= now() - make_interval(days => least(greatest(p_days, 1), 90))
    and not (exists (select 1 from public.weather_aside wa where wa.station_id = n.station_id and wa.slot_start = to_timestamp(floor(extract(epoch from n."timestamp") / 900) * 900)))
  group by 1
  order by 1
$function$;
-- closed to the public: it reads the sound labels (label_privacy.sql, Dec 2 2026)
revoke execute on function public.audio_group_counts(text, integer) from public, anon, authenticated;

create or replace function public.public_summary(p_days integer default 30)
returns jsonb
language sql
stable
set search_path = public
as $function$
  with raw as (
    select n.station_id, n.event_class, n.dba, n.dbc, n."timestamp",
           (exists (select 1 from public.weather_aside wa where wa.station_id = n.station_id and wa.slot_start = to_timestamp(floor(extract(epoch from n."timestamp") / 900) * 900))) as wx
    from public.noise_logs n
    where n.is_siren = false
      and n.event_class is not null
      and n."timestamp" >= now() - make_interval(days => least(greatest(p_days, 1), 90))
  ),
  ev as (select * from raw where not wx),
  per as (
    select station_id,
           sum(case when event_class in ('A', 'A_LF') then 1 else 0 end) as a,
           sum(case when event_class = 'LF' then 1 else 0 end) as lf,
           max(case when event_class in ('A', 'A_LF') then dba end) as peak_a
    from ev
    group by station_id
  )
  select jsonb_build_object(
    'generated_at', now(),
    'days', least(greatest(p_days, 1), 90),
    'total_311', (select coalesce(sum(r.total_submitted), 0) from public.report_stats r),
    'flagged', jsonb_build_object(
      'a',  (select count(*) from ev where event_class in ('A', 'A_LF')),
      'lf', (select count(*) from ev where event_class = 'LF'),
      'latest_lf', (select jsonb_build_object('timestamp', n."timestamp", 'station_id', n.station_id, 'dba', n.dba, 'dbc', n.dbc)
                    from public.noise_logs n
                    where n.is_siren = false and n.event_class = 'LF'
                      and not (exists (select 1 from public.weather_aside wa where wa.station_id = n.station_id and wa.slot_start = to_timestamp(floor(extract(epoch from n."timestamp") / 900) * 900)))
                    order by n."timestamp" desc limit 1)
    ),
    'loud', jsonb_build_object(
      'flagged', (select count(*) from ev),
      'n100',    (select count(*) from ev where dba >= 100 or dbc >= 100),
      'max_dba', (select max(dba) from ev),
      'max_dbc', (select max(dbc) from ev)
    ),
    'weather', jsonb_build_object(
      'set_aside',    (select count(*) from raw where wx),
      'set_aside_lf', (select count(*) from raw where wx and event_class = 'LF'),
      'all_events',   (select count(*) from raw)
    ),
    'stations', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', s.id,
               'a',  coalesce(p.a, 0),
               'lf', coalesce(p.lf, 0),
               'peak_a', p.peak_a,
               'first_reading', (select min(t.first_at) from (
                                   select min(h.hour_start) as first_at from public.noise_hourly h where h.station_id = s.id
                                   union all
                                   select min(n."timestamp") from public.noise_logs n where n.station_id = s.id) t)
             ) order by s.id)
      from public.stations s
      left join per p on p.station_id = s.id
      where s.is_active is true
    ), '[]'::jsonb)
  );
$function$;
grant execute on function public.public_summary(integer) to anon, authenticated;

notify pgrst, 'reload schema';

-- ===== STEPS (one at a time, without the leading "--") =====================================================================
-- Step 1: fill the history once (a few seconds):
--   select public.weather_aside_refresh(now() - interval '92 days', now());
--   select public.peak_share_refresh(14);
-- Step 2: run it every hour, 12 minutes past (after weather-collect at 7 past):
--   select cron.schedule('weather-aside', '12 * * * *', 'select public.speedup_refresh()');
-- To stop it:  select cron.unschedule('weather-aside');   (counts then fall back to whatever weather_aside last held)
