-- Loud-event summary per station, for comparing against military and conflict-noise benchmarks.
-- Read-only. Paste the whole thing into the Supabase SQL editor, press Run, and copy the result table.
-- Change the 30 days on the two lines marked <-- to look at a different window.
-- Night = 10 pm to 7 am Denver time. Sirens are left out. Monitored hours come from noise_hourly,
-- so outages don't drag the per-day rates down.

with ev as (
  select station_id,
         "timestamp" at time zone 'America/Denver' as local_ts,
         dba::double precision as dba,
         dbc::double precision as dbc,
         event_class,
         (extract(hour from "timestamp" at time zone 'America/Denver') >= 22
          or extract(hour from "timestamp" at time zone 'America/Denver') < 7) as is_night
  from public.noise_logs
  where event_class is not null
    and is_siren is not true
    and "timestamp" >= now() - interval '30 days'                       -- <--
),
up as (
  select station_id,
         count(*) filter (where readings > 0) as hours_up,
         count(*) filter (where readings > 0
                            and (extract(hour from hour_start at time zone 'America/Denver') >= 22
                                 or extract(hour from hour_start at time zone 'America/Denver') < 7)) as night_hours_up
  from public.noise_hourly
  where hour_start >= now() - interval '30 days'                        -- <--
  group by 1
),
per_night as (   -- a night is credited to the evening it started (shift back 12 h)
  select station_id, (local_ts - interval '12 hours')::date as night_of, count(*) as n
  from ev where is_night group by 1, 2
),
per_hour as (
  select station_id, date_trunc('hour', local_ts) as hr, count(*) as n
  from ev group by 1, 2
)
select e.station_id,
       min(e.local_ts)::date                                                   as first_day,
       max(e.local_ts)::date                                                   as last_day,
       round(u.hours_up / 24.0, 1)                                             as days_monitored,
       count(*)                                                                as events,
       round(count(*) / nullif(u.hours_up / 24.0, 0), 1)                       as events_per_day,
       count(*) filter (where e.is_night)                                      as night_events,
       round(count(*) filter (where e.is_night) / nullif(u.night_hours_up / 9.0, 0), 1) as events_per_night,
       count(*) filter (where extract(hour from e.local_ts) < 5)               as events_midnight_to_5am,
       (select max(n) from per_night p where p.station_id = e.station_id)      as busiest_night,
       (select max(n) from per_hour  h where h.station_id = e.station_id)      as busiest_hour,
       round(max(e.dba)::numeric, 1)                                           as max_dba,
       round(max(e.dbc)::numeric, 1)                                           as max_dbc,
       round((percentile_cont(0.5) within group (order by e.dba))::numeric, 1) as median_event_dba,
       round((percentile_cont(0.9) within group (order by e.dba))::numeric, 1) as p90_event_dba,
       count(*) filter (where e.dba >= 90)                                     as events_90plus_dba,
       count(*) filter (where e.dba >= 95)                                     as events_95plus_dba,
       count(*) filter (where e.dba >= 100)                                    as events_100plus_dba,
       count(*) filter (where e.dbc >= 104)                                    as events_104plus_dbc,
       count(*) filter (where e.event_class in ('LF', 'A_LF'))                 as rumble_events
from ev e
left join up u on u.station_id = e.station_id
group by e.station_id, u.hours_up, u.night_hours_up
order by e.station_id;
