-- NIGHT REACH: how loud the loudest night-time passes at a monitor are, for the "One of the loudest, one trip" card on the
-- Night Noise page. The page turns the level into how many residents along the street it reaches (2020 Census blocks).
--
-- WHAT IT RETURNS, per monitor: the 99th percentile dBA (the loudest 1%) of very loud night-time events (10 PM to 7 AM Denver
-- time, 85+ dBA, sirens and times set aside for wind or rain left out) over the last p_days days (default 90, so the number
-- moves slowly), with how many events it is based on and the date of the first one.
-- Read-only and public like the event log. Paste the whole file and press Run. Safe to run again.

create or replace function public.night_loud_level(p_days int default 90, p_pct real default 0.99)
returns table (station_id text, level_dba real, events bigint, nights real, first_event timestamptz)
language sql
stable
security invoker
set search_path = public
as $$
  select l.station_id,
         round(percentile_cont(least(greatest(coalesce(p_pct, 0.99), 0.5), 0.999)) within group (order by l.dba)::numeric, 1)::real,
         count(*),
         round((extract(epoch from (now() - min(l."timestamp"))) / 86400)::numeric, 1)::real,
         min(l."timestamp")
  from public.noise_logs l
  where l.event_class in ('A', 'A_LF')
    and l.is_siren is not true
    and l."timestamp" >= now() - make_interval(days => least(greatest(coalesce(p_days, 90), 7), 365))
    and (extract(hour from l."timestamp" at time zone 'America/Denver') >= 22
         or extract(hour from l."timestamp" at time zone 'America/Denver') < 7)
    and not public.in_weather_set_aside(l.station_id, l."timestamp")
  group by l.station_id
  order by 1
$$;
grant execute on function public.night_loud_level(int, real) to anon, authenticated;

notify pgrst, 'reload schema';

-- CHECK (run on its own). Federal, Oct 2026 test data: about 100 dBA, from roughly 250+ events.
--   select * from public.night_loud_level(90);

-- ===== COUNTING RUMBLE (added Nov 1 2026) ==================================================================================
-- For the map's "Counting rumble" view (a dBC scenario). Per monitor, over the same nights and with the same exclusions:
--   level_dbc     the loudest 1% (p_pct) by dBC of ALL loud night events, rumble-only ones included (event classes A, A_LF, LF)
--   events_all    how many loud night events that is
--   events_dba    how many of them were loud by dBA (A, A_LF), as in night_loud_level
-- The page shows events_all / events_dba as "about N times as many loud events as dBA alone shows".
create or replace function public.night_loud_level_dbc(p_days int default 90, p_pct real default 0.99)
returns table (station_id text, level_dbc real, events_all bigint, events_dba bigint, nights real)
language sql
stable
security invoker
set search_path = public
as $$
  select l.station_id,
         round(percentile_cont(least(greatest(coalesce(p_pct, 0.99), 0.5), 0.999)) within group (order by l.dbc)::numeric, 1)::real,
         count(*),
         count(*) filter (where l.event_class in ('A', 'A_LF')),
         round((extract(epoch from (now() - min(l."timestamp"))) / 86400)::numeric, 1)::real
  from public.noise_logs l
  where l.event_class in ('A', 'A_LF', 'LF')
    and l.dbc is not null
    and l.is_siren is not true
    and l."timestamp" >= now() - make_interval(days => least(greatest(coalesce(p_days, 90), 7), 365))
    and (extract(hour from l."timestamp" at time zone 'America/Denver') >= 22
         or extract(hour from l."timestamp" at time zone 'America/Denver') < 7)
    and not public.in_weather_set_aside(l.station_id, l."timestamp")
  group by l.station_id
  order by 1
$$;
grant execute on function public.night_loud_level_dbc(int, real) to anon, authenticated;

notify pgrst, 'reload schema';

-- CHECK (run on its own). Federal, Nov 1 2026: about 104 dBC, 1,085 events, 158 of them loud by dBA.
--   select * from public.night_loud_level_dbc(90);
