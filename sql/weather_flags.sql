-- WEATHER FLAGS: hourly wind and rain at each monitor, so events recorded in high wind or rain can be set aside.
--
-- WHY: wind blowing across a microphone makes low-frequency noise. That raises dBC far more than dBA, which is the same
-- signature as an intense rumble, so windy hours can add rumble events that aren't vehicles. Rain is less of a problem
-- but also changes what the monitor hears (wet roads make tires louder). Standard practice for outdoor noise measurement
-- is to set aside readings taken in high wind or rain. On Federal Blvd in the 30 days to Oct 24 2026, about 15% of loud
-- events fell in hours this rule flags.
--
-- WHAT IT ADDS (nothing is deleted, and no existing count changes yet):
--   weather_hourly      one row per monitor per UTC hour: wind speed, gusts (mph, 10 m above ground) and precipitation (mm).
--                       From Open-Meteo (free, no key), for each monitor's public map pin (a few blocks from the monitor,
--                       which is far closer than the weather model's own grid, so it makes no difference).
--   weather_requests    bookkeeping: web requests sent and not yet read (pg_net answers a moment after it is asked).
--   weather_is_bad()    THE RULE, in one place: an hour is set aside when the sustained wind is 11 mph (5 m/s) or more,
--                       a gust reaches 30 mph or more, or at least 0.2 mm of rain or snow (water) falls in the hour.
--                       (Oct 24 2026: first tried gusts 25+ and any rain = 22% of events; the weather archive logs trace
--                       drizzle that never fell, and Denver gusts to 25 on ordinary days. This rule set aside about 15%.)
--   weather_flags       a view: station, hour, and set_aside true/false. Public, like noise_hourly.
--   weather_collect()   run every hour: reads the answers to last hour's requests, then asks again for the last 2 days.
--   weather_backfill()  run once: asks Open-Meteo's archive for the last N days, so the history is flagged too.
--
-- NEXT STEP (a separate file, once this has run for a day): make the site's counts leave out set-aside hours, and add a
-- weather column to the CSV.
--
-- Needs the pg_net and pg_cron extensions (already on: the Telegram alerts use them). Safe to run more than once.
-- Paste PART 1 whole and press Run. Then do the STEPS one at a time.

-- ===== PART 1: tables, the rule, the view and the two functions ==========================================================
create table if not exists public.weather_hourly (
  station_id  text        not null,
  hour_start  timestamptz not null,           -- start of the UTC hour
  wind_mph    real,                           -- mean wind speed at 10 m in the hour
  gust_mph    real,                           -- strongest gust at 10 m in the hour
  precip_mm   real,                           -- rain, snow or drizzle in the hour (water equivalent)
  source      text        not null default 'forecast',   -- 'forecast' (recent, model analysis) or 'archive' (reanalysis)
  updated_at  timestamptz not null default now(),
  primary key (station_id, hour_start)
);
comment on table public.weather_hourly is 'Hourly wind and precipitation at each monitor, from Open-Meteo. Filled by weather_collect() and weather_backfill(). Tiny: 24 rows per monitor per day.';

alter table public.weather_hourly enable row level security;
drop policy if exists "public can read weather" on public.weather_hourly;
create policy "public can read weather" on public.weather_hourly for select to anon, authenticated using (true);
revoke all on public.weather_hourly from anon, authenticated;
grant select on public.weather_hourly to anon, authenticated;

create table if not exists public.weather_requests (
  request_id   bigint      primary key,       -- pg_net request id
  station_id   text        not null,
  source       text        not null,
  requested_at timestamptz not null default now()
);
alter table public.weather_requests enable row level security;   -- no policies: private bookkeeping
revoke all on public.weather_requests from anon, authenticated;

-- THE RULE. Change the numbers here and every count that uses weather_flags follows.
create or replace function public.weather_is_bad(p_wind real, p_gust real, p_precip real)
returns boolean
language sql
immutable
as $$
  select coalesce(p_wind, 0) >= 11 or coalesce(p_gust, 0) >= 30 or coalesce(p_precip, 0) >= 0.2
$$;
grant execute on function public.weather_is_bad(real, real, real) to anon, authenticated;

drop view if exists public.weather_flags;
create view public.weather_flags with (security_invoker = true) as
  select station_id, hour_start, wind_mph, gust_mph, precip_mm,
         public.weather_is_bad(wind_mph, gust_mph, precip_mm) as set_aside
  from public.weather_hourly;
revoke all on public.weather_flags from anon, authenticated;
grant select on public.weather_flags to anon, authenticated;

-- Reads every answered request into weather_hourly (past hours only), forgets requests that failed or are over 6 hours old,
-- then (unless p_ask is false) asks Open-Meteo again for each active monitor: the last 2 days plus today.
create or replace function public.weather_collect(p_ask boolean default true)
returns text
language plpgsql
set search_path = public
as $fn$
declare
  r record;
  j jsonb;
  n_rows bigint := 0;
  n_read int := 0;
  n_asked int := 0;
  this_hour timestamptz := date_trunc('hour', now());
begin
  for r in
    select q.request_id, q.station_id, q.source, q.requested_at, h.status_code, h.content, h.timed_out, h.error_msg
    from public.weather_requests q
    left join net._http_response h on h.id = q.request_id
  loop
    if r.status_code is null and r.timed_out is not true and r.error_msg is null then
      -- no answer yet: keep waiting, but give up after 6 hours (pg_net keeps answers about that long)
      if r.requested_at < now() - interval '6 hours' then
        delete from public.weather_requests where request_id = r.request_id;
      end if;
      continue;
    end if;
    if r.status_code = 200 then
      begin
        j := r.content::jsonb;
        insert into public.weather_hourly as w (station_id, hour_start, wind_mph, gust_mph, precip_mm, source, updated_at)
        select r.station_id,
               (t.ts || ':00+00')::timestamptz,
               (j #>> array['hourly', 'wind_speed_10m', (t.i - 1)::text])::real,
               (j #>> array['hourly', 'wind_gusts_10m', (t.i - 1)::text])::real,
               (j #>> array['hourly', 'precipitation',  (t.i - 1)::text])::real,
               r.source,
               now()
        from jsonb_array_elements_text(j -> 'hourly' -> 'time') with ordinality as t(ts, i)
        where (t.ts || ':00+00')::timestamptz < this_hour                                    -- never store forecast hours
          and (j #>> array['hourly', 'wind_speed_10m', (t.i - 1)::text]) is not null          -- the archive leaves the newest days empty
        on conflict (station_id, hour_start) do update
          set wind_mph = excluded.wind_mph, gust_mph = excluded.gust_mph, precip_mm = excluded.precip_mm,
              source = excluded.source, updated_at = excluded.updated_at;
        get diagnostics n_rows = row_count;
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
                '&hourly=wind_speed_10m,wind_gusts_10m,precipitation&wind_speed_unit=mph&timezone=UTC',
                round(r.latitude::numeric, 4), round(r.longitude::numeric, 4))),
              r.id, 'forecast');
      n_asked := n_asked + 1;
    end loop;
  end if;
  return format('read %s answers, asked again for %s monitors', n_read, n_asked);
end
$fn$;
revoke all on function public.weather_collect(boolean) from public, anon, authenticated;

-- One-time history: asks the archive for each active monitor from p_days ago to yesterday. The next weather_collect()
-- reads the answers (or run  select public.weather_collect(false);  a minute later to read them without asking again).
create or replace function public.weather_backfill(p_days int default 60)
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
              'https://archive-api.open-meteo.com/v1/archive?latitude=%s&longitude=%s&start_date=%s&end_date=%s'
              '&hourly=wind_speed_10m,wind_gusts_10m,precipitation&wind_speed_unit=mph&timezone=UTC',
              round(r.latitude::numeric, 4), round(r.longitude::numeric, 4),
              to_char((now() at time zone 'UTC')::date - greatest(1, least(p_days, 365)), 'YYYY-MM-DD'),
              to_char((now() at time zone 'UTC')::date - 1, 'YYYY-MM-DD'))),
            r.id, 'archive');
    n := n + 1;
  end loop;
  return format('asked the archive for %s monitors; run select public.weather_collect(false); in a minute to read the answers', n);
end
$fn$;
revoke all on function public.weather_backfill(int) from public, anon, authenticated;


-- ===== STEPS: one at a time, copy each statement WITHOUT the leading "--" ================================================
-- Step 1: fill the history (the last 60 days):
--   select public.weather_backfill(60);
-- Step 2: wait a minute, then read the answers (it says how many it read; expect one per active monitor):
--   select public.weather_collect(false);
-- Step 3: fill the last 2 days from the regular source, then read it a minute later:
--   select public.weather_collect();
--   select public.weather_collect(false);
-- Step 4: check: one row per monitor, about 24 hours a day, and the share of hours set aside:
--   select station_id, count(*) as hours, min(hour_start) as first_hour, max(hour_start) as last_hour,
--          round(100.0 * avg(set_aside::int), 1) as pct_hours_set_aside
--   from public.weather_flags group by 1 order by 1;
-- Step 5: run it every hour, at 7 minutes past:
--   select cron.schedule('weather-collect', '7 * * * *', 'select public.weather_collect()');
-- Step 6 (any time): how many loud events each monitor would set aside over the last 30 days:
--   select l.station_id,
--          count(*) as events,
--          count(*) filter (where f.set_aside) as set_aside,
--          round(100.0 * count(*) filter (where f.set_aside) / count(*), 1) as pct_set_aside,
--          count(*) filter (where f.set_aside and l.event_class = 'LF') as rumbles_set_aside,
--          count(*) filter (where f.hour_start is null) as no_weather_yet
--   from public.noise_logs l
--   left join public.weather_flags f on f.station_id = l.station_id and f.hour_start = date_trunc('hour', l."timestamp")
--   where l.event_class is not null and l.is_siren is not true and l."timestamp" >= now() - interval '30 days'
--   group by 1 order by 1;
--
-- To stop the hourly job:  select cron.unschedule('weather-collect');
