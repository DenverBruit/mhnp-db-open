-- PASS LOG: every loud vehicle pass, including the ones just under the event rules, for research.
--
-- WHY: the site counts events (85+ dBA, or an intense rumble). That's the right public line, but arguing for a specific limit
-- takes the whole picture: how many passes would a 90 dBC limit catch? How many would have broken the 82 dB(A) limit Denver
-- repealed in 2025, or Colorado Springs' 80? The minute summaries (noise_minute) show time spent above any level, but not
-- how many vehicles. This log records each pass once, with its highest dBA and highest dBC, so any limit becomes a count.
--
-- WHAT IT ADDS (nothing existing changes; no site count, CSV or 311 report reads this table):
--   noise_passes        one row per pass at or above 75 dBA or 85 dBC (main.py PASS_FLOOR_DBA / PASS_FLOOR_DBC): when it
--                       started and peaked, the highest dBA and the highest dBC it reached (each with the other scale's
--                       level from that same reading, so the bass gap is exact), how long it lasted, its sound exposure
--                       (lae / lce), the quiet level just before it, and is_event (whether it also met the event rules).
--                       Public, like noise_minute. Roughly 0.1-0.4 MB per monitor per day; check after a week (below).
--   device_push_passes()  how a Pi uploads a batch of passes (its device token decides the station, as for minutes).
--   research_passes     THE ONE TO USE: every pass, with the event details (class, category, siren flag, sound source)
--                       filled in when the pass is also an event in noise_logs, and a quiet-hours flag. One row per loud
--                       vehicle, so nothing gets counted twice. Public, like the tables it reads.
--   unmatched_events()  a check: events with no pass around them (there should be none once passes are flowing).
--   pass_counts()       for a station and period: how many passes reached each level, dBA and dBC, in 1 dB steps, with
--                       the average a day and how many were near misses (not events). Hours set aside for wind or rain
--                       (weather_flags.sql) are left out by default.
--
-- ORDER DOESN'T MATTER: until this file runs, a Pi with the new main.py keeps its passes locally and retries hourly.
-- Needs device_auth.sql (and research_data.sql for the days-measured figure). Safe to run more than once. Paste the whole
-- file and press Run.
--
-- WHAT A PASS ISN'T: the monitor can't tell a vehicle's weight, so a pass may be a bus or a heavy truck, which have higher
-- limits (Denver's old rule: 90 dB(A) at 50 ft over 10,000 lb). Sirens aren't screened out here (events are, by the audio
-- model). Treat counts against car limits as estimates, and keep them out of the headline numbers.

-- ===== The table ==============================================================================================================
create table if not exists public.noise_passes (
  station_id  text        not null,
  start_at    timestamptz not null,           -- when the pass began (its first second at or over a floor)
  peak_at     timestamptz,                    -- its loudest second
  max_dba     real        not null,           -- highest quarter-second dBA in the pass
  dbc_at_max_dba real,                        -- dBC of that same reading
  max_dbc     real        not null,           -- highest quarter-second dBC in the pass (often a different reading)
  dba_at_max_dbc real,                        -- dBA of that same reading: max_dbc - dba_at_max_dbc is the bass gap at the bass peak
  duration_s  real,                           -- seconds from the first to the last loud second
  seconds     smallint,                       -- one-second windows in the pass
  lae         real,                           -- sound exposure level of the pass, dBA re 1 s (its total A-weighted energy)
  lce         real,                           -- the same in dBC
  base_dba    real,                           -- median dBA of the quiet seconds just before it (null right after another sound)
  base_dbc    real,
  is_event    boolean     not null default false,   -- some second of it also met the event rules (85+ dBA or the rumble rule)
  ended       text,                           -- why it closed: quiet, split (a second vehicle), max_length, gap, flush
  received_at timestamptz not null default now(),
  primary key (station_id, start_at)
);
-- (an earlier draft of this file had no paired levels: add them if the table already exists)
alter table public.noise_passes add column if not exists dbc_at_max_dba real;
alter table public.noise_passes add column if not exists dba_at_max_dbc real;
comment on table public.noise_passes is 'One row per loud pass (75+ dBA or 85+ dBC), events and near misses alike (main.py PASS_LOG). Research only: not counted on the site. See pass_counts().';
create index if not exists noise_passes_station_peak_idx on public.noise_passes (station_id, max_dba, max_dbc);

alter table public.noise_passes enable row level security;
drop policy if exists "public can read passes" on public.noise_passes;
create policy "public can read passes" on public.noise_passes for select to anon, authenticated using (true);
revoke all on public.noise_passes from anon, authenticated;
grant select on public.noise_passes to anon, authenticated;

-- ===== Upload =================================================================================================================
-- A Pi uploads up to 500 passes at a time. Bad rows are skipped, copies of stored passes are ignored. Returns rows stored.
create or replace function public.device_push_passes(p_token text, p_rows jsonb)
returns integer
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  d public.devices := public._device_from_token(p_token);
  n integer;
begin
  if d.station_id is null then
    raise exception 'device % has no station assigned', d.hardware_serial;
  end if;
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) > 500 then
    raise exception 'p_rows must be an array of at most 500 passes';
  end if;
  insert into public.noise_passes as p (station_id, start_at, peak_at, max_dba, dbc_at_max_dba, max_dbc, dba_at_max_dbc,
                                        duration_s, seconds, lae, lce, base_dba, base_dbc, is_event, ended)
  select d.station_id, x.start_at, x.peak_at, x.max_dba, x.dbc_at_max_dba, x.max_dbc, x.dba_at_max_dbc,
         x.duration_s, x.seconds, x.lae, x.lce, x.base_dba, x.base_dbc, coalesce(x.is_event, false), left(x.ended, 20)
  from jsonb_to_recordset(p_rows) as x(start_at timestamptz, peak_at timestamptz, max_dba real, dbc_at_max_dba real,
                                        max_dbc real, dba_at_max_dbc real,
                                        duration_s real, seconds smallint, lae real, lce real,
                                        base_dba real, base_dbc real, is_event boolean, ended text)
  where x.start_at is not null and x.start_at <= now() + interval '10 minutes'
    and x.max_dba between 0 and 160 and x.max_dbc between 0 and 160
    and coalesce(x.duration_s, 0) between 0 and 600
    and coalesce(x.dbc_at_max_dba, 0) between 0 and 160 and coalesce(x.dba_at_max_dbc, 0) between 0 and 160
    and coalesce(x.base_dba, 0) between 0 and 160 and coalesce(x.base_dbc, 0) between 0 and 160
  on conflict (station_id, start_at) do nothing;
  get diagnostics n = row_count;
  return n;
end
$fn$;
revoke all on function public.device_push_passes(text, jsonb) from public;
grant execute on function public.device_push_passes(text, jsonb) to anon, authenticated, service_role;

-- ===== One row per loud vehicle: passes with their event details ============================================================
-- Every event is also a pass (the pass log uses the same rules with lower floors, so each event's most severe second falls
-- inside a pass). This lines each event up with the pass around it, by time, so data users get one file. A pass that holds
-- two events (rare: the two logs split a sound at slightly different moments) shows the more severe one and events_in_pass = 2.
create or replace view public.research_passes with (security_invoker = true) as
select p.station_id, p.start_at, p.peak_at,
       p.max_dba, p.dbc_at_max_dba, p.max_dbc, p.dba_at_max_dbc,
       round((p.max_dbc - p.dba_at_max_dbc)::numeric, 1)::real as bass_gap_at_max_dbc,
       p.duration_s, p.seconds, p.lae, p.lce, p.base_dba, p.base_dbc,
       p.is_event,
       e."timestamp" as event_at, e.event_class,
       case e.event_class when 'A' then 'Very loud' when 'LF' then 'Intense rumble'
                          when 'A_LF' then 'Very loud + intense rumble' end as category,
       e.is_siren, null::text as audio_group, coalesce(e.n, 0)::int as events_in_pass,
       (extract(hour from coalesce(p.peak_at, p.start_at) at time zone 'America/Denver') >= 22
        or extract(hour from coalesce(p.peak_at, p.start_at) at time zone 'America/Denver') < 7) as quiet_hours,
       p.ended
from public.noise_passes p
left join lateral (
  select l."timestamp", l.event_class, l.is_siren, count(*) over () as n
  from public.noise_logs l
  where l.station_id = p.station_id and l.event_class is not null
    and l."timestamp" >= p.start_at - interval '1 second'
    and l."timestamp" <  p.start_at + make_interval(secs => coalesce(p.seconds, ceil(p.duration_s)::int, 30) + 1)
  order by case l.event_class when 'A_LF' then 3 when 'A' then 2 else 1 end desc, l.dbc desc
  limit 1
) e on true;
comment on view public.research_passes is 'One row per loud pass (75+ dBA or 85+ dBC), with event details when the pass is also an event. The table to hand data users.';
grant select on public.research_passes to anon, authenticated;

-- Events in a period with no pass around them. Expect none for time the pass log was running; a few right around a monitor
-- restart are possible. Anything more means the two logs disagree, and the pass rules need a look.
create or replace function public.unmatched_events(p_station text, p_from timestamptz, p_to timestamptz)
returns table ("timestamp" timestamptz, event_class text, dba real, dbc real)
language sql stable security invoker
set search_path = public
as $$
  select l."timestamp", l.event_class, l.dba::real, l.dbc::real
  from public.noise_logs l
  where l.station_id = p_station and l.event_class is not null
    and l."timestamp" >= p_from and l."timestamp" < p_to
    and not exists (
      select 1 from public.noise_passes p
      where p.station_id = l.station_id
        and l."timestamp" >= p.start_at - interval '1 second'
        and l."timestamp" <  p.start_at + make_interval(secs => coalesce(p.seconds, ceil(p.duration_s)::int, 30) + 1))
  order by 1;
$$;
grant execute on function public.unmatched_events(text, timestamptz, timestamptz) to anon, authenticated;

-- ===== Counts at every level ==================================================================================================
-- For one station and period: per scale ('dBA', 'dBC') and level (1 dB steps), how many passes reached it, how many of those
-- were near misses (not events), and the average a day. days_measured comes from the minute summaries (readings received /
-- readings in a day), so a monitor that was down half the time isn't averaged over days it missed. Hours flagged for wind or
-- rain are left out unless p_include_weather is true (and are left out of days_measured too).
create or replace function public.pass_counts(p_station text, p_from timestamptz, p_to timestamptz,
                                              p_include_weather boolean default false)
returns table (scale text, level integer, passes bigint, near_misses bigint, per_day real, days_measured real)
language plpgsql stable security invoker
set search_path = public, pg_temp
as $fn$
declare
  use_weather boolean := not p_include_weather and to_regclass('public.weather_flags') is not null;
  skip timestamptz[] := '{}';
  days real;
begin
  if use_weather then
    execute 'select coalesce(array_agg(hour_start), ''{}'') from public.weather_flags
             where station_id = $1 and set_aside and hour_start >= date_trunc(''hour'', $2) and hour_start < $3'
      into skip using p_station, p_from, p_to;
  end if;

  if to_regclass('public.noise_minute') is not null then
    execute 'select sum(n) / (240.0 * 60 * 24) from public.noise_minute
             where station_id = $1 and minute_start >= $2 and minute_start < $3
               and date_trunc(''hour'', minute_start) <> all ($4)'
      into days using p_station, p_from, p_to, skip;
  end if;
  if days is null or days <= 0 then
    days := extract(epoch from (p_to - p_from)) / 86400.0;   -- no minute data: the whole period
  end if;

  return query
  with p as (
    select np.max_dba, np.max_dbc, np.is_event from public.noise_passes np
    where np.station_id = p_station and np.start_at >= p_from and np.start_at < p_to
      and date_trunc('hour', np.start_at) <> all (skip)
  ),
  lv as (
    select 'dBA'::text as sc, g as lvl from generate_series(70, 110) g
    union all
    select 'dBC', g from generate_series(80, 120) g
  )
  select lv.sc, lv.lvl,
         count(p.*) filter (where (lv.sc = 'dBA' and p.max_dba >= lv.lvl) or (lv.sc = 'dBC' and p.max_dbc >= lv.lvl)),
         count(p.*) filter (where not p.is_event and ((lv.sc = 'dBA' and p.max_dba >= lv.lvl) or (lv.sc = 'dBC' and p.max_dbc >= lv.lvl))),
         round((count(p.*) filter (where (lv.sc = 'dBA' and p.max_dba >= lv.lvl) or (lv.sc = 'dBC' and p.max_dbc >= lv.lvl)) / days)::numeric, 1)::real,
         round(days::numeric, 2)::real
  from lv left join p on true
  group by lv.sc, lv.lvl
  order by lv.sc, lv.lvl;
end
$fn$;
grant execute on function public.pass_counts(text, timestamptz, timestamptz, boolean) to anon, authenticated;

-- ===== CHECKS (run one at a time, without the leading "--") ==================================================================
-- After a Pi has run the new main.py for about 10 minutes (it uploads every 5 minutes):
--   select station_id, count(*) as passes, count(*) filter (where is_event) as events, min(start_at), max(start_at)
--   from public.noise_passes group by 1;
-- The latest passes, events marked:
--   select start_at, max_dba, max_dbc, bass_gap_at_max_dbc, duration_s, category, is_siren, quiet_hours
--   from public.research_passes where station_id = 'meter-01' order by start_at desc limit 20;
-- Events the pass log missed since it started (should be empty):
--   select * from public.unmatched_events('meter-01', (select min(start_at) from public.noise_passes where station_id = 'meter-01'), now());
-- Counts at every level for the last 7 days (dBA rows 70-110, dBC rows 80-120):
--   select * from public.pass_counts('meter-01', now() - interval '7 days', now());
-- Just a few levels: Colorado Springs' 80 dB(A) at 25 ft is about 74 at the monitor's 50 ft, Denver's repealed 82 about 76
-- (6 dB per doubling of distance, an estimate); and three possible dBC limits:
--   select scale, level, passes, near_misses, per_day from public.pass_counts('meter-01', now() - interval '7 days', now())
--   where (scale = 'dBA' and level in (74, 76, 85)) or (scale = 'dBC' and level in (85, 90, 95));
-- How big the table is getting (about 0.1-0.4 MB per monitor per day expected):
--   select pg_size_pretty(pg_total_relation_size('public.noise_passes')), count(*) from public.noise_passes;
--
-- RETENTION (only if storage gets tight): keep the last year of passes:
--   delete from public.noise_passes where start_at < now() - interval '365 days';
