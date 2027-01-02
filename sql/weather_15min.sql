-- WEATHER, 15 MINUTES AT A TIME: finer rain screening, plus each monitor's own ears as a second opinion.
--
-- WHY: until now an event was set aside when its whole HOUR was windy or rainy at the monitor, using hourly model weather.
-- Rain is local and often short, so hourly was too coarse both ways: a 10-minute shower set aside a full hour, and a shower
-- the model placed or timed a little wrong was missed. This file:
--
--   1. FIXES A ONE-HOUR SHIFT. Open-Meteo reports hourly rain and gusts as the total / maximum of the PRECEDING hour (its
--      08:00 value covers 07:00-08:00). weather_hourly stored that value on the 08:00-09:00 row, so rain and gusts were set
--      aside one hour late. weather_collect() now stores them on the hour they happened. (Wind speed is an instant value
--      at the start of the hour and is unchanged.) Re-run the backfill (STEP 3) so the history is corrected too.
--   2. ADDS 15-MINUTE RAIN (weather_15min) from Open-Meteo's 15-minute data, which in North America comes from NOAA's
--      HRRR model (3 km grid). A 15-minute slot is set aside for rain when it, or the slot just before or after it, has
--      0.1 mm or more. The neighbours cover small timing errors and the minutes a road stays wet; they also fill a gap in
--      the data: HRRR's 15-minute rain often reads 0 in the slot that ends on the hour.
--   3. ADDS "RAIN THE MONITOR HEARD" (weather_acoustic), from the minute data (research_data.sql). Rain on the street raises the
--      steady background (LA90, the level exceeded 90% of the time) and makes it less bassy (LC90 - LA90 shrinks: drops and
--      tyre spray are broadband). Each slot is compared with the same monitor's usual background at that hour of the day
--      over the previous 14 days (dry slots only). It is "heard rain" when
--         the background bass gap is 4 dB or more below usual AND LA90 is 3 dB or more above usual, OR
--         LA90 is 8 dB or more above usual.
--      Tested on meter-01, Oct 26-29 2026: it flagged 13 of the 22 slots of the Oct 26 overnight rain (it heard the rain
--      start at about 1:30 AM; the hourly model had it starting at 2 AM, and the 15-minute model at 1:00) and none of 340 dry
--      slots. It works best at night; in the daytime traffic hides the change. It needs 5 days of minute data at that hour
--      before it gives an answer. Switch it off in weather_acoustic_on() if it ever misbehaves.
--      A change of meter hardware changes what "usual" sounds like, so meter-01's "usual" starts again on Jan 1 2027
--      (heard_rain_restart.sql); no heard rain there until it has 5 days, about Jan 6.
--
-- WHAT DECIDES: weather_slot_reason(station, slot) returns 'meter test', 'wind', 'rain', 'rain (heard)' or null. in_weather_set_aside()
-- (weather_counts.sql) now asks it, so every count on the site follows. The page reads weather_set_aside_slots() for the
-- station panel and the spreadsheet. weather_flags (hour by hour, used by the heat map and the bursts chart) now marks an
-- hour when ANY of its four slots is set aside.
--
-- Wind stays hourly (11 mph average or 30 mph gust in the hour), and a windy hour sets aside all four of its slots.
--
-- NEEDS: weather_flags.sql, weather_counts.sql, research_data.sql and meter_test_times.sql already run. Safe to run more than once.
-- Paste PART 1 whole and press Run. Then do the STEPS one at a time.

-- ===== PART 1 ==============================================================================================================

-- ---- 15-minute rain -------------------------------------------------------------------------------------------------------
create table if not exists public.weather_15min (
  station_id  text        not null,
  slot_start  timestamptz not null,           -- start of the 15 minutes (UTC); Open-Meteo labels it with the END time
  precip_mm   real,                           -- rain, snow or drizzle in those 15 minutes (water equivalent)
  updated_at  timestamptz not null default now(),
  primary key (station_id, slot_start)
);
comment on table public.weather_15min is 'Precipitation per 15 minutes at each monitor (Open-Meteo minutely_15, HRRR-based in North America). Filled by weather_collect() and weather_backfill_15min().';
alter table public.weather_15min enable row level security;
drop policy if exists "public can read 15-minute weather" on public.weather_15min;
create policy "public can read 15-minute weather" on public.weather_15min for select to anon, authenticated using (true);
revoke all on public.weather_15min from anon, authenticated;
grant select on public.weather_15min to anon, authenticated;

-- ---- rain the monitor heard -----------------------------------------------------------------------------------------------
create table if not exists public.weather_acoustic (
  station_id  text        not null,
  slot_start  timestamptz not null,
  minutes     smallint    not null,           -- minutes of data in the slot (needs 10+)
  la90        real,                           -- median of the minutes' LA90
  gap90       real,                           -- median of the minutes' LC90 - LA90 (the background's bass gap)
  base_la90   real,                           -- usual LA90 for this hour of day (previous 14 days, dry slots)
  base_gap90  real,
  base_days   smallint,                       -- days behind the usual values (needs 5+)
  wet         boolean     not null default false,
  updated_at  timestamptz not null default now(),
  primary key (station_id, slot_start)
);
comment on table public.weather_acoustic is 'Per 15 minutes: did the monitor''s steady background sound like rain? Filled by weather_acoustic_fill() from noise_minute.';
alter table public.weather_acoustic enable row level security;
drop policy if exists "public can read acoustic weather" on public.weather_acoustic;
create policy "public can read acoustic weather" on public.weather_acoustic for select to anon, authenticated using (true);
revoke all on public.weather_acoustic from anon, authenticated;
grant select on public.weather_acoustic to anon, authenticated;

-- ---- the rule, in one place -----------------------------------------------------------------------------------------------
create or replace function public.weather_acoustic_on() returns boolean language sql immutable as $$ select true $$;

create or replace function public.weather_slot_of(p_ts timestamptz)
returns timestamptz language sql immutable as $$
  select date_trunc('hour', p_ts) + make_interval(mins => (floor(extract(minute from p_ts) / 15) * 15)::int)
$$;

-- 'meter test', 'wind', 'rain', 'rain (heard)' or null (not set aside)
create or replace function public.weather_slot_reason(p_station text, p_slot timestamptz)
returns text
language sql
stable
security invoker
set search_path = public
as $$
  select case
    when public.meter_test_slot(p_station, p_slot) then 'meter test'   -- our own tests at the monitor (meter_test_times.sql)
    when exists (select 1 from public.weather_hourly h
                 where h.station_id = p_station and h.hour_start = date_trunc('hour', p_slot)
                   and (coalesce(h.wind_mph, 0) >= 11 or coalesce(h.gust_mph, 0) >= 30))
      then 'wind'
    when exists (select 1 from public.weather_15min q
                 where q.station_id = p_station
                   and q.slot_start between p_slot - interval '15 minutes' and p_slot + interval '15 minutes'
                   and q.precip_mm >= 0.1)
      then 'rain'
    -- no 15-minute data for this hour (older history): fall back to the hourly total
    when not exists (select 1 from public.weather_15min q
                     where q.station_id = p_station and q.slot_start >= date_trunc('hour', p_slot)
                       and q.slot_start < date_trunc('hour', p_slot) + interval '1 hour')
         and exists (select 1 from public.weather_hourly h
                     where h.station_id = p_station and h.hour_start = date_trunc('hour', p_slot)
                       and coalesce(h.precip_mm, 0) >= 0.2)
      then 'rain'
    when public.weather_acoustic_on()
         and exists (select 1 from public.weather_acoustic a
                     where a.station_id = p_station and a.slot_start = p_slot and a.wet)
      then 'rain (heard)'
  end
$$;
grant execute on function public.weather_slot_reason(text, timestamptz) to anon, authenticated;

-- the test every count uses (weather_counts.sql): now by 15-minute slot instead of by hour
create or replace function public.in_weather_set_aside(p_station text, p_ts timestamptz)
returns boolean
language sql
stable
security invoker
set search_path = public
as $$
  select public.weather_slot_reason(p_station, public.weather_slot_of(p_ts)) is not null
$$;
grant execute on function public.in_weather_set_aside(text, timestamptz) to anon, authenticated;

-- the set-aside slots for one monitor over a time range (the page's station panel and spreadsheet)
create or replace function public.weather_set_aside_slots(p_station text, p_from timestamptz, p_to timestamptz)
returns table (slot_start timestamptz, reason text)
language sql
stable
security invoker
set search_path = public
as $$
  select s.slot_start, r.reason
  from generate_series(public.weather_slot_of(greatest(p_from, p_to - interval '92 days')),
                       public.weather_slot_of(p_to), interval '15 minutes') as s(slot_start)
  cross join lateral (select public.weather_slot_reason(p_station, s.slot_start) as reason) r
  where r.reason is not null
  order by 1
$$;
grant execute on function public.weather_set_aside_slots(text, timestamptz, timestamptz) to anon, authenticated;

-- hour by hour (heat map, bursts chart): an hour is set aside when any of its four slots is. Same columns as before.
create or replace view public.weather_flags with (security_invoker = true) as
  select h.station_id, h.hour_start, h.wind_mph, h.gust_mph, h.precip_mm,
         exists (select 1 from generate_series(0, 3) k
                 where public.weather_slot_reason(h.station_id, h.hour_start + make_interval(mins => k * 15)) is not null) as set_aside
  from public.weather_hourly h;
revoke all on public.weather_flags from anon, authenticated;
grant select on public.weather_flags to anon, authenticated;

-- ---- filling "rain the monitor heard" -------------------------------------------------------------------------------------
-- Works out the completed 15-minute slots between p_from and p_to (all monitors, or one). Returns the number of slots written.
create or replace function public.weather_acoustic_fill(p_from timestamptz, p_to timestamptz, p_station text default null)
returns integer
language plpgsql
set search_path = public
as $fn$
declare
  n integer;
begin
  with mins as (
    select m.station_id, public.weather_slot_of(m.minute_start) as slot_start, m.la90, m.lc90 - m.la90 as gap
    from public.noise_minute m
    where (p_station is null or m.station_id = p_station)
      and m.minute_start >= public.weather_slot_of(p_from) - interval '14 days'
      and m.minute_start < least(p_to, now())
      and m.la90 is not null and m.lc90 is not null
  ),
  slots as (
    select station_id, slot_start, count(*)::int as minutes,
           percentile_cont(0.5) within group (order by la90) as la90,
           percentile_cont(0.5) within group (order by gap) as gap90,
           extract(hour from slot_start at time zone 'America/Denver')::int as local_hour,
           (slot_start at time zone 'America/Denver')::date as local_day
    from mins group by 1, 2
    having count(*) >= 10
  ),
  dry as (    -- slots not set aside for any reason: the "usual" comes only from these
    select s.* from slots s
    where public.weather_slot_reason(s.station_id, s.slot_start) is null
  ),
  target as (
    select s.* from slots s
    where s.slot_start >= public.weather_slot_of(p_from) and s.slot_start + interval '15 minutes' <= least(p_to, now())
  ),
  judged as (
    select t.station_id, t.slot_start, t.minutes, t.la90, t.gap90, b.base_la90, b.base_gap90, b.base_days
    from target t
    cross join lateral (
      select percentile_cont(0.5) within group (order by d.la90) as base_la90,
             percentile_cont(0.5) within group (order by d.gap90) as base_gap90,
             count(distinct d.local_day)::int as base_days
      from dry d
      where d.station_id = t.station_id and d.local_hour = t.local_hour
        and d.slot_start < t.slot_start and d.slot_start >= t.slot_start - interval '14 days'
        -- New hardware at meter-01 from Jan 1 2027 (midnight Denver): slots from then on compare only with its own readings.
        -- Earlier slots are judged as before. (heard_rain_restart.sql)
        and (t.station_id <> 'meter-01' or t.slot_start < '2027-01-01 07:00+00'::timestamptz
             or d.slot_start >= '2027-01-01 07:00+00'::timestamptz)
    ) b
  )
  insert into public.weather_acoustic as w (station_id, slot_start, minutes, la90, gap90, base_la90, base_gap90, base_days, wet, updated_at)
  select station_id, slot_start, minutes, la90, gap90, base_la90, base_gap90, base_days,
         coalesce(base_days >= 5 and (
           (gap90 <= base_gap90 - 4 and la90 >= base_la90 + 3) or la90 >= base_la90 + 8), false),
         now()
  from judged
  on conflict (station_id, slot_start) do update
    set minutes = excluded.minutes, la90 = excluded.la90, gap90 = excluded.gap90, base_la90 = excluded.base_la90,
        base_gap90 = excluded.base_gap90, base_days = excluded.base_days, wet = excluded.wet, updated_at = excluded.updated_at;
  get diagnostics n = row_count;
  return n;
end
$fn$;
revoke all on function public.weather_acoustic_fill(timestamptz, timestamptz, text) from public, anon, authenticated;

-- ---- collecting: hourly wind, rain on the right hour, and 15-minute rain -------------------------------------------------
-- Same job as before (weather-collect, 7 minutes past each hour). Changes: rain and gusts are stored on the hour they happened;
-- the regular request also asks for 15-minute rain; and at the end it works out "rain the monitor heard" for the last 3 hours.
create or replace function public.weather_collect(p_ask boolean default true)
returns text
language plpgsql
set search_path = public
as $fn$
declare
  r record;
  j jsonb;
  n_read int := 0;
  n_asked int := 0;
  n_heard int := 0;
  this_hour timestamptz := date_trunc('hour', now());
begin
  for r in
    select q.request_id, q.station_id, q.source, q.requested_at, h.status_code, h.content, h.timed_out, h.error_msg
    from public.weather_requests q
    left join net._http_response h on h.id = q.request_id
  loop
    if r.status_code is null and r.timed_out is not true and r.error_msg is null then
      if r.requested_at < now() - interval '6 hours' then
        delete from public.weather_requests where request_id = r.request_id;
      end if;
      continue;
    end if;
    if r.status_code = 200 then
      begin
        j := r.content::jsonb;
        if j ? 'hourly' then
          -- wind speed is the value AT the hour's start; rain and gusts are labelled with the hour's END (the next label)
          insert into public.weather_hourly as w (station_id, hour_start, wind_mph, gust_mph, precip_mm, source, updated_at)
          select r.station_id,
                 (t.ts || ':00+00')::timestamptz,
                 (j #>> array['hourly', 'wind_speed_10m', (t.i - 1)::text])::real,
                 (j #>> array['hourly', 'wind_gusts_10m', t.i::text])::real,
                 (j #>> array['hourly', 'precipitation',  t.i::text])::real,
                 case when r.source = 'archive' then 'archive' else 'forecast' end,
                 now()
          from jsonb_array_elements_text(j -> 'hourly' -> 'time') with ordinality as t(ts, i)
          where (t.ts || ':00+00')::timestamptz < this_hour                                     -- whole past hours only
            and (j #>> array['hourly', 'wind_speed_10m', (t.i - 1)::text]) is not null
            and (j #>> array['hourly', 'precipitation', t.i::text]) is not null                -- the hour's end is known
          on conflict (station_id, hour_start) do update
            set wind_mph = excluded.wind_mph, gust_mph = excluded.gust_mph, precip_mm = excluded.precip_mm,
                source = excluded.source, updated_at = excluded.updated_at;
        end if;
        if j ? 'minutely_15' then
          insert into public.weather_15min as w (station_id, slot_start, precip_mm, updated_at)
          select r.station_id,
                 (t.ts || ':00+00')::timestamptz - interval '15 minutes',
                 (j #>> array['minutely_15', 'precipitation', (t.i - 1)::text])::real,
                 now()
          from jsonb_array_elements_text(j -> 'minutely_15' -> 'time') with ordinality as t(ts, i)
          where (t.ts || ':00+00')::timestamptz <= now()                                          -- past slots only
            and (j #>> array['minutely_15', 'precipitation', (t.i - 1)::text]) is not null
          on conflict (station_id, slot_start) do update
            set precip_mm = excluded.precip_mm, updated_at = excluded.updated_at;
        end if;
        n_read := n_read + 1;
      exception when others then
        raise warning 'weather_collect: could not read the answer for % (%): %', r.station_id, r.request_id, sqlerrm;
      end;
    else
      raise warning 'weather_collect: request % for % failed (status %, %)', r.request_id, r.station_id, r.status_code, coalesce(r.error_msg, 'no message');
    end if;
    delete from public.weather_requests where request_id = r.request_id;
  end loop;

  if p_ask then
    for r in
      select s.id, s.latitude, s.longitude
      from public.stations s
      where coalesce(s.status, 'active') = 'active' and s.is_active is not false
        and s.latitude is not null and s.longitude is not null
    loop
      insert into public.weather_requests (request_id, station_id, source)
      values (net.http_get(url := format(
                'https://api.open-meteo.com/v1/forecast?latitude=%s&longitude=%s&past_days=2&forecast_days=1'
                '&hourly=wind_speed_10m,wind_gusts_10m,precipitation&minutely_15=precipitation&wind_speed_unit=mph&timezone=UTC',
                round(r.latitude::numeric, 4), round(r.longitude::numeric, 4))),
              r.id, 'forecast');
      n_asked := n_asked + 1;
    end loop;
  end if;

  -- rain the monitor heard, for the last 3 hours (needs the minute data; quietly does nothing without it)
  begin
    n_heard := public.weather_acoustic_fill(now() - interval '3 hours', now());
  exception when others then
    raise warning 'weather_collect: acoustic check skipped: %', sqlerrm;
  end;
  return format('read %s answers, asked again for %s monitors, judged %s slots by ear', n_read, n_asked, n_heard);
end
$fn$;
revoke all on function public.weather_collect(boolean) from public, anon, authenticated;

-- One-time 15-minute history: the forecast service keeps up to 92 days of past 15-minute data. The next weather_collect()
-- reads the answers (or run  select public.weather_collect(false);  a minute later).
create or replace function public.weather_backfill_15min(p_days int default 60)
returns text
language plpgsql
set search_path = public
as $fn$
declare
  r record;
  n int := 0;
begin
  for r in
    select s.id, s.latitude, s.longitude
    from public.stations s
    where coalesce(s.status, 'active') = 'active' and s.is_active is not false
      and s.latitude is not null and s.longitude is not null
  loop
    insert into public.weather_requests (request_id, station_id, source)
    values (net.http_get(url := format(
              'https://api.open-meteo.com/v1/forecast?latitude=%s&longitude=%s&past_days=%s&forecast_days=1'
              '&minutely_15=precipitation&timezone=UTC',
              round(r.latitude::numeric, 4), round(r.longitude::numeric, 4), greatest(1, least(p_days, 92)))),
            r.id, 'forecast15');
    n := n + 1;
  end loop;
  return format('asked for %s days of 15-minute rain for %s monitors; run select public.weather_collect(false); in a minute', greatest(1, least(p_days, 92)), n);
end
$fn$;
revoke all on function public.weather_backfill_15min(int) from public, anon, authenticated;

notify pgrst, 'reload schema';

-- ===== STEPS: one at a time, copy each statement WITHOUT the leading "--" ================================================
-- Step 1: ask for 60 days of 15-minute rain, and the hourly history again (so the one-hour shift is corrected):
--   select public.weather_backfill_15min(60);
--   select public.weather_backfill(60);
-- Step 2: wait a minute, then read the answers (expect 2 answers per monitor):
--   select public.weather_collect(false);
-- Step 3: work out "rain the monitor heard" for the whole minute-data history (a few seconds):
--   select public.weather_acoustic_fill('2026-10-25', now());
-- Step 4: check the Oct 26 overnight rain on Federal (Denver time). Expect 'rain' from about 1 AM to 7 AM, with some slots
--         also heard by the monitor (heard = true):
--   select to_char(s at time zone 'America/Denver', 'Mon DD HH12:MI AM') as slot,
--          public.weather_slot_reason('meter-01', s) as reason,
--          q.precip_mm, a.la90, a.base_la90, a.gap90, a.base_gap90, a.wet as heard
--   from generate_series('2026-10-26 06:30+00'::timestamptz, '2026-10-26 14:00+00', interval '15 minutes') s
--   left join public.weather_15min q on q.station_id = 'meter-01' and q.slot_start = s
--   left join public.weather_acoustic a on a.station_id = 'meter-01' and a.slot_start = s
--   order by s;
-- Step 5: how much is set aside now, last 14 days, against before (the weather share on How It Works updates by itself):
--   select public.public_summary(14) -> 'weather';
--
-- The hourly job ('weather-collect') keeps running as before; nothing to reschedule.
-- To stop using the monitor's ears:  create or replace function public.weather_acoustic_on() returns boolean language sql immutable as $$ select false $$;
