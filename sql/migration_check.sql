-- MIGRATION CHECK (read-only: changes nothing). Paste the whole thing into the Supabase SQL editor and run it.
-- One row per check: what it looked at, what it found, and DONE / NOT RUN / CHECK.
with
cols as (
  select table_name, column_name from information_schema.columns where table_schema = 'public'
),
ev as (
  select count(*) filter (where audio_group = 'vehicle')                                      as vehicle_rows,
         count(*) filter (where event_class is not null and event_class not in ('A','A_LF','LF')) as bad_class_rows,
         count(*) filter (where event_class is not null)                                       as events,
         string_agg(distinct coalesce(audio_group, '(none)'), ', ' order by coalesce(audio_group, '(none)'))
           filter (where event_class is not null and is_siren is not true)                     as groups_in_use
  from public.noise_logs
),
st as (
  select count(*) as stations,
         count(*) filter (where id like 'host-d%')       as placeholders,
         count(*) filter (where corridor_blank)          as blank_corridors
  from (
    select s.id,
           case when exists (select 1 from cols where table_name = 'stations' and column_name = 'corridor')
                then (xpath('/row/b/text()', query_to_xml(format(
                       'select (corridor is null or btrim(corridor) = %L) as b from public.stations where id = %L', '', s.id),
                       false, true, '')))[1]::text::boolean
                else true end as corridor_blank
    from public.stations s
    where s.is_active is true
  ) x
)
select * from (values
  (1, 'audio_relabel.sql (step 3)',
      case when exists (select 1 from cols where table_name = 'noise_logs' and column_name = 'audio_group_v1')
           then 'audio_group_v1 column exists' else 'no audio_group_v1 column' end,
      case when exists (select 1 from cols where table_name = 'noise_logs' and column_name = 'audio_group_v1')
           then 'DONE' else 'NOT RUN' end),
  (2, 'audio_group_merge.sql',
      (select vehicle_rows from ev) || ' events still labelled ''vehicle''',
      case when (select vehicle_rows from ev) = 0 then 'DONE' else 'NOT RUN' end),
  (3, 'audio groups in use (events)',
      (select coalesce(groups_in_use, '(none)') from ev),
      case when (select groups_in_use from ev) ~ '(^|, )vehicle(,|$)' then 'CHECK' else 'OK' end),
  (4, 'event classes valid (event_class_relabel)',
      (select bad_class_rows from ev) || ' of ' || (select events from ev) || ' events have a class other than A, A_LF, LF',
      case when (select bad_class_rows from ev) = 0 then 'OK' else 'CHECK' end),
  (5, 'stations_host_wanted.sql part 1',
      case when exists (select 1 from cols where table_name = 'stations' and column_name = 'status')
           then 'status column exists' else 'no status column' end,
      case when exists (select 1 from cols where table_name = 'stations' and column_name = 'status')
           then 'DONE' else 'NOT RUN' end),
  (6, 'stations_host_wanted.sql part 2',
      (select placeholders from st) || ' "Host wanted" placeholders (host-d02 ... host-d11 = 10 expected)',
      case when (select placeholders from st) = 10 then 'DONE'
           when (select placeholders from st) = 0 then 'NOT RUN' else 'CHECK' end),
  (7, 'stations_corridor.sql part 1',
      case when not exists (select 1 from cols where table_name = 'stations' and column_name = 'corridor') then 'no corridor column'
           else 'corridor column; trigger '
                || case when exists (select 1 from pg_trigger where tgname = 'stations_set_corridor' and not tgisinternal)
                        then 'present' else 'MISSING' end
                || '; ' || (select blank_corridors from st) || ' active station(s) with a blank corridor' end,
      case when not exists (select 1 from cols where table_name = 'stations' and column_name = 'corridor') then 'NOT RUN'
           when exists (select 1 from pg_trigger where tgname = 'stations_set_corridor' and not tgisinternal)
                and (select blank_corridors from st) = 0 then 'DONE'
           else 'CHECK' end),
  (8, 'stations_corridor.sql part 2',
      case when has_column_privilege('anon', 'public.stations', 'address', 'SELECT')
           then 'the public key CAN read stations.address' else 'the public key cannot read stations.address' end,
      case when has_column_privilege('anon', 'public.stations', 'address', 'SELECT') then 'NOT RUN' else 'DONE' end),
  (9, 'stations_corridor.sql part 3 (optional)',
      case when exists (select 1 from cols where table_name = 'stations' and column_name = 'exact_latitude')
           then 'exact_latitude column exists (public pins rounded)' else 'pins not rounded' end,
      case when exists (select 1 from cols where table_name = 'stations' and column_name = 'exact_latitude')
           then 'DONE' else 'OPTIONAL' end)
) as t(n, migration, finding, status)
order by n;
