-- ADMIN HEALTH: the data behind the "System health" tab on the private admin page (admin.html).
--
-- WHAT TO RUN, AND IN WHAT ORDER: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again.
-- It needs the files that make the things it reads (device_auth, devices_health, devices_restarts, wifi_signal, calibration,
-- report_filer, quiet_pi_alerts, whats_installed, api_grants). When several parts change: database (this file), then the website.
-- It changes nothing that exists: it adds one small table and one read-only function.
--
-- What this creates
--   * public.maintenance_log: a private table YOU fill in from the admin page ("Log maintenance"): the date a windscreen, membrane,
--     calibrator check or other chore was done, and how many days until it is due again. Nothing measures these, so this is the
--     only record. Only a signed-in admin (the same is_admin() check as the inbox) can read or change it.
--   * public.admin_health(): ONE read-only call that gathers the whole picture for the page: every Pi's last check-in, temperature,
--     throttling, restarts and Wi-Fi; how many hours in the last day each meter sent fewer readings than normal; the 311 queue;
--     the database size against the free plan's 500 MB; the scheduled jobs and how their last run went; anything whats_installed()
--     flags; alert states; calibration status; and the maintenance log. It refuses anyone who is not a signed-in admin, and the
--     public key cannot even call it.
--
-- Dec 10 2026 ADDITION (same file; safe to run again): each scheduled job in admin_health() now also reports how long its last run
--   took and its slowest run in the past 24 hours ('last_secs', 'slowest_24h_secs'), read from cron.job_run_details. No new table or
--   job. The Scheduled jobs table on the admin page shows them (amber from 30 s, red from 120 s), so a slow job shows up before it
--   becomes a problem on the small shared database. Run this file, then merge the website change.

-- Nov 30 2026 ADDITIONS (still the same file; safe to run again):
--   * public.db_size_snapshots + take_db_snapshot(): one row a day (Denver day) with the whole database's size and every public
--     table's size, filled by the 'db-snapshot' job at 09:43 UTC (2:43 AM Denver in winter). admin_health() compares the live size
--     with the oldest snapshot from the last 8 days that is at least 20 hours old, so the first estimate shows about a day after
--     this file is run. It returns bytes a day, the fastest-growing tables and the days until the 500 MB is full (database.trend).
--   * database.retention: how far back each big table goes (routine readings, events, minute summaries, passes, hourly summaries)
--     with an estimated row count. Only routine readings have a rule: the 'noise-prune' job keeps 72 hours and runs once a day, so
--     they are normally up to about 96 hours old just before it runs.
--   * public.backup_status + record_backup(): the nightly backup (DenverBruit/mhnp-backups) reports in here, so the page can say when
--     the last good one was and whether the last attempt failed. record_backup() can be called with the secret key only.
--     THE BACKUP WORKFLOW MUST CALL IT (one extra step, see "BACKUP CHECK-IN" in PART 1b). Until it does, the page shows a
--     "No backup has checked in yet" watch item.
--
-- Dec 6 2026 ADDITION (same file; safe to run again): admin_health() also returns night_baseline, one entry per monitor from
-- public.night_baseline_report() (sql/night_baseline.sql: the automatic drift check on the quiet 1-4 AM level). Run night_baseline.sql
-- first; until then the key is an empty list and nothing breaks. The tab shows it as a "Night baseline" card and the worth-a-look list.
--
-- Nothing here sends a message or changes a meter. Private addresses and device tokens are never included.

-- ===== PART 1: the maintenance log ==========================================================================================
create table if not exists public.maintenance_log (
  id             bigint generated always as identity primary key,
  created_at     timestamptz not null default now(),
  station_id     text,                                   -- 'meter-01', 'mhnp-311', ...; empty for the whole system
  item           text        not null check (item in ('windscreen', 'membrane', 'calibration_check', 'enclosure_check', 'sd_card', 'other')),
  done_on        date        not null,
  interval_days  integer     check (interval_days is null or interval_days between 1 and 3650),   -- days until due again; empty = no schedule
  notes          text        check (notes is null or length(notes) <= 500)
);

alter table public.maintenance_log enable row level security;
select public.grant_api_access('public.maintenance_log');          -- private: only the secret key by default
-- The admin page signs in as a logged-in user (role "authenticated"), so give that role the table; the policies below decide who.
grant select, insert, update, delete on public.maintenance_log to authenticated;
-- Supabase's defaults hand a new table to the public key too (and extra rights like TRUNCATE, which skip row-level security).
-- Take those back: the public key gets nothing from this table, and a signed-in admin gets only the four ordinary rights.
revoke all on public.maintenance_log from anon, public;
revoke truncate, references, trigger on public.maintenance_log from authenticated;

drop policy if exists "admins read maintenance_log"   on public.maintenance_log;
drop policy if exists "admins add maintenance_log"    on public.maintenance_log;
drop policy if exists "admins change maintenance_log" on public.maintenance_log;
drop policy if exists "admins delete maintenance_log" on public.maintenance_log;
create policy "admins read maintenance_log"   on public.maintenance_log for select to authenticated using (public.is_admin());
create policy "admins add maintenance_log"    on public.maintenance_log for insert to authenticated with check (public.is_admin());
create policy "admins change maintenance_log" on public.maintenance_log for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "admins delete maintenance_log" on public.maintenance_log for delete to authenticated using (public.is_admin());

-- ===== PART 1b: database size snapshots and the backup check-in (Nov 30 2026) ===============================================
-- One row a day, kept for a year. Private: only the secret key (and the SECURITY DEFINER functions below) can touch it.
create table if not exists public.db_size_snapshots (
  day         date        primary key,                 -- the Denver day the snapshot belongs to
  taken_at    timestamptz not null default now(),
  db_bytes    bigint      not null,                    -- the whole database
  table_bytes jsonb       not null default '{}'::jsonb -- {"table name": total bytes incl. indexes} for every table in public
);
alter table public.db_size_snapshots enable row level security;
select public.grant_api_access('public.db_size_snapshots');          -- private: only the secret key by default
revoke all on public.db_size_snapshots from anon, authenticated, public;

create or replace function public.take_db_snapshot()
returns void
language plpgsql security definer
set search_path = public, pg_temp
as $fn$
begin
  insert into public.db_size_snapshots (day, taken_at, db_bytes, table_bytes)
  select (now() at time zone 'America/Denver')::date, now(), pg_database_size(current_database()),
         coalesce((select jsonb_object_agg(c.relname, pg_total_relation_size(c.oid))
                     from pg_class c join pg_namespace n on n.oid = c.relnamespace
                    where n.nspname = 'public' and c.relkind = 'r'), '{}'::jsonb)
  on conflict (day) do nothing;                           -- the first snapshot of a Denver day is the one kept
  delete from public.db_size_snapshots where day < (now() at time zone 'America/Denver')::date - 400;
end
$fn$;
revoke all on function public.take_db_snapshot() from public, anon, authenticated;
grant execute on function public.take_db_snapshot() to service_role;

-- the daily job (replaced if it exists, so re-running this file keeps one)
select cron.unschedule(jobid) from cron.job where jobname = 'db-snapshot';
select cron.schedule('db-snapshot', '43 9 * * *', 'select public.take_db_snapshot()');

-- The backup's check-in: ONE row (id = 1). A failed attempt keeps the time of the last good backup.
create table if not exists public.backup_status (
  id              integer     primary key default 1 check (id = 1),
  last_attempt_at timestamptz,
  last_ok         boolean,                  -- did the last attempt work?
  last_ok_at      timestamptz,              -- when the last GOOD backup finished (kept through failures)
  last_bytes      bigint,                   -- size of the last good backup
  last_note       text check (last_note is null or length(last_note) <= 300)
);
alter table public.backup_status enable row level security;
select public.grant_api_access('public.backup_status');               -- private: only the secret key by default
revoke all on public.backup_status from anon, authenticated, public;

create or replace function public.record_backup(p_ok boolean, p_bytes bigint default null, p_note text default null)
returns void
language plpgsql security definer
set search_path = public, pg_temp
as $fn$
begin
  insert into public.backup_status as b (id, last_attempt_at, last_ok, last_ok_at, last_bytes, last_note)
  values (1, now(), p_ok, case when p_ok then now() end, case when p_ok then p_bytes end, left(p_note, 300))
  on conflict (id) do update set
    last_attempt_at = now(),
    last_ok         = p_ok,
    last_ok_at      = case when p_ok then now() else b.last_ok_at end,
    last_bytes      = case when p_ok then p_bytes else b.last_bytes end,
    last_note       = left(p_note, 300);
end
$fn$;
-- Only the secret (service_role) key may call it. The public key and signed-in users cannot.
revoke all on function public.record_backup(boolean, bigint, text) from public, anon, authenticated;
grant execute on function public.record_backup(boolean, bigint, text) to service_role;

-- BACKUP CHECK-IN: the nightly workflow in DenverBruit/mhnp-backups (.github/workflows/backup.yml) ends with a step, "Report to the
-- admin page", that runs this function through psql as the small `backup_reporter` login (secret SUPABASE_REPORT_DB_URL; see backup_logins.sql; no API key needed). It runs
-- even when an earlier step failed. It is the same as running, in the SQL editor:
--   select public.record_backup(true, 52428800);                      -- the backup worked (second number = its size in bytes)
--   select public.record_backup(false, null, 'dump failed');          -- it did not (the last good time is kept)

select public.take_db_snapshot();            -- the first snapshot, so the growth estimate can start

-- ===== PART 2: the one read-only call for the page ==========================================================================
create or replace function public.admin_health()
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $fn$
declare
  v_devices  jsonb;
  v_reports  jsonb;
  v_db       jsonb;
  v_errors   jsonb := '[]'::jsonb;   -- sections that could not be read (shown on the page instead of looking empty)
  v_jobs     jsonb := '[]'::jsonb;
  v_install  jsonb := '[]'::jsonb;
  v_alerts   jsonb;
  v_cal      jsonb := '[]'::jsonb;
  v_maint    jsonb;
  v_recent   jsonb;
  v_snap     record;
  v_trend    jsonb := jsonb_build_object('ready', false);
  v_ret      jsonb := '[]'::jsonb;
  v_backup   jsonb := jsonb_build_object('checked_in', false);
  v_size     bigint;
  v_days     numeric;
  v_rate     numeric;
  v_grow     jsonb;
  v_warn     real;
  v_crit     real;
  v_night    jsonb := '[]'::jsonb;
begin
  if not public.is_admin() then
    raise exception 'admins only' using errcode = '42501';
  end if;

  select coalesce(temp_warn_c, 75), coalesce(temp_crit_c, 80) into v_warn, v_crit from public.alert_settings limit 1;
  v_warn := coalesce(v_warn, 75); v_crit := coalesce(v_crit, 80);

  -- every Pi. "thin hours" = whole hours in the last 24 with fewer than 200 readings (normal is about 240: one every 15 seconds);
  -- an hour with no row at all counts too. The hour in progress is left out.
  select coalesce(jsonb_agg(x.j order by x.sort_key), '[]'::jsonb) into v_devices
  from (
    select coalesce(d.station_id, 'filer ' || right(d.hardware_serial, 4)) as sort_key,
           jsonb_build_object(
             'name',                  coalesce(d.station_id, 'filer ' || right(d.hardware_serial, 4)),
             'role',                  d.role,
             'status',                d.status,
             'station_active',        coalesce(s.is_active, true),     -- false = a hidden test station such as bench-zero
             'last_seen',             d.last_seen,
             'cpu_temp_c',            d.cpu_temp_c,
             'cpu_temp_max_c',        d.cpu_temp_max_c,
             'throttled_now',         d.throttled_now,
             'throttled_since_boot',  d.throttled_since_boot,
             'booted_at',             d.booted_at,
             'monitor_started_at',    d.monitor_started_at,
             'last_watchdog_at',      d.last_watchdog_at,
             'last_watchdog_reason',  d.last_watchdog_reason,
             'sensor_power_cycles',   d.sensor_power_cycles,
             'wifi_signal_dbm',       d.wifi_signal_dbm,
             'wifi_signal_min_dbm',   d.wifi_signal_min_dbm,
             'cal_source',            d.cal_source,
             'cal_dba_applied',       d.cal_dba_applied,
             'thin_hours_24h', case when d.role = 'meter' and d.station_id is not null then
                (select count(*) from generate_series(date_trunc('hour', now()) - interval '24 hours',
                                                      date_trunc('hour', now()) - interval '1 hour', interval '1 hour') g(h)
                  left join public.noise_hourly nh on nh.station_id = d.station_id and nh.hour_start = g.h
                  where coalesce(nh.readings, 0) < 200) end,
             'thin_hour_starts', case when d.role = 'meter' and d.station_id is not null then
                (select coalesce(jsonb_agg(t.h order by t.h desc), '[]'::jsonb) from (
                   select g.h from generate_series(date_trunc('hour', now()) - interval '24 hours',
                                                   date_trunc('hour', now()) - interval '1 hour', interval '1 hour') g(h)
                   left join public.noise_hourly nh on nh.station_id = d.station_id and nh.hour_start = g.h
                   where coalesce(nh.readings, 0) < 200 order by g.h desc limit 8) t) end
           ) as j
    from public.devices d
    left join public.stations s on s.id = d.station_id
  ) x;

  -- the 311 queue ('pending', 'processing' and 'submitting' are still open)
  select jsonb_build_object(
           'open',              count(*) filter (where status in ('pending', 'processing', 'submitting')),
           'oldest_open_at',    min(created_at) filter (where status in ('pending', 'processing', 'submitting')),
           'last_completed_at', max(processed_at) filter (where status = 'completed'),
           'completed_30d',     count(*) filter (where status = 'completed' and created_at >= now() - interval '30 days'),
           'failed_30d',        count(*) filter (where status in ('failed', 'unconfirmed') and created_at >= now() - interval '30 days')
         ) into v_reports
  from public.pending_reports;

  -- database size against the free plan's 500 MB
  v_size := pg_database_size(current_database());
  select jsonb_build_object(
           'size_bytes',  v_size,
           'limit_bytes', 524288000,
           'top_tables',  (select coalesce(jsonb_agg(jsonb_build_object('name', t.relname, 'bytes', t.sz) order by t.sz desc), '[]'::jsonb)
                             from (select c.relname, pg_total_relation_size(c.oid) as sz
                                     from pg_class c join pg_namespace n on n.oid = c.relnamespace
                                    where n.nspname = 'public' and c.relkind = 'r'
                                    order by pg_total_relation_size(c.oid) desc limit 5) t)
         ) into v_db;

  -- growth: today's size against the oldest snapshot from the last 8 days that is at least 20 hours old
  begin
    select s.taken_at, s.db_bytes, s.table_bytes into v_snap from public.db_size_snapshots s
     where s.taken_at >= now() - interval '8 days' and s.taken_at <= now() - interval '20 hours'
     order by s.taken_at limit 1;
    if found then
      v_days := extract(epoch from now() - v_snap.taken_at) / 86400.0;
      v_rate := (v_size - v_snap.db_bytes) / v_days;
      select coalesce(jsonb_agg(jsonb_build_object('name', g.name, 'bytes_per_day', g.bpd) order by g.bpd desc), '[]'::jsonb) into v_grow
        from (select c.relname as name, round((pg_total_relation_size(c.oid) - coalesce((v_snap.table_bytes ->> c.relname)::bigint, 0)) / v_days) as bpd
                from pg_class c join pg_namespace n on n.oid = c.relnamespace
               where n.nspname = 'public' and c.relkind = 'r'
               order by 2 desc limit 3) g
       where g.bpd > 0;
      v_trend := jsonb_build_object('ready', true, 'since', v_snap.taken_at, 'bytes_per_day', round(v_rate),
                                    'days_left', case when v_rate > 0 then round(((524288000 - v_size) / v_rate)::numeric, 1) end,
                                    'growers', v_grow);
    end if;
  exception when others then
    v_trend := jsonb_build_object('ready', false);
    v_errors := v_errors || jsonb_build_object('section', 'database growth', 'error', left(sqlerrm, 200));
  end;
  v_db := v_db || jsonb_build_object('trend', v_trend);

  -- data kept: how far back each big table goes. Only routine readings have a rule (the noise-prune job: 72 hours, once a day).
  begin
    select jsonb_build_array(
      jsonb_build_object('key', 'routine', 'label', 'Routine readings', 'keep_hours', 72,
        'oldest_at', (select min(l."timestamp") from public.noise_logs l where l.event_class is null and l.is_exceedance is not true and (l.dba is null or l.dba < 85)),
        'rows_estimate', (select greatest(c.reltuples, 0)::bigint from pg_class c where c.oid = 'public.noise_logs'::regclass)),
      jsonb_build_object('key', 'events', 'label', 'Loud events (kept forever)', 'keep_hours', null,
        'oldest_at', (select min(l."timestamp") from public.noise_logs l where l.event_class is not null or l.is_exceedance is true or l.dba >= 85),
        'rows_estimate', null),
      jsonb_build_object('key', 'minute', 'label', 'Minute summaries', 'keep_hours', null,
        'oldest_at', (select min(m.minute_start) from public.noise_minute m),
        'rows_estimate', (select greatest(c.reltuples, 0)::bigint from pg_class c where c.oid = 'public.noise_minute'::regclass)),
      jsonb_build_object('key', 'passes', 'label', 'Vehicle passes', 'keep_hours', null,
        'oldest_at', (select min(p.start_at) from public.noise_passes p),
        'rows_estimate', (select greatest(c.reltuples, 0)::bigint from pg_class c where c.oid = 'public.noise_passes'::regclass)),
      jsonb_build_object('key', 'hourly', 'label', 'Hourly summaries', 'keep_hours', null,
        'oldest_at', (select min(h.hour_start) from public.noise_hourly h),
        'rows_estimate', (select greatest(c.reltuples, 0)::bigint from pg_class c where c.oid = 'public.noise_hourly'::regclass))
    ) into v_ret;
  exception when others then
    v_ret := '[]'::jsonb;
    v_errors := v_errors || jsonb_build_object('section', 'data kept', 'error', left(sqlerrm, 200));
  end;
  v_db := v_db || jsonb_build_object('retention', v_ret);

  -- the backup's check-in
  begin
    select jsonb_build_object('checked_in', true, 'last_attempt_at', b.last_attempt_at, 'last_ok', b.last_ok,
                              'last_ok_at', b.last_ok_at, 'last_bytes', b.last_bytes, 'last_note', left(b.last_note, 200))
      into v_backup from public.backup_status b where b.id = 1;
    v_backup := coalesce(v_backup, jsonb_build_object('checked_in', false));
  exception when others then
    v_backup := jsonb_build_object('checked_in', false);
    v_errors := v_errors || jsonb_build_object('section', 'backup', 'error', left(sqlerrm, 200));
  end;

  -- scheduled jobs and how their last run went (pg_cron)
  begin
    select coalesce(jsonb_agg(jsonb_build_object('name', j.jobname, 'schedule', j.schedule, 'active', j.active,
                                                 'last_run', lr.start_time, 'last_status', lr.status,
                                                 'last_message', left(lr.return_message, 200),
                                                 'last_secs', round(lr.secs::numeric, 1), 'slowest_24h_secs', round(sl.secs::numeric, 1)) order by j.jobname), '[]'::jsonb)
      into v_jobs
      from cron.job j
      left join lateral (select d.start_time, d.status, d.return_message, extract(epoch from (d.end_time - d.start_time)) as secs
                           from cron.job_run_details d where d.jobid = j.jobid order by d.start_time desc limit 1) lr on true
      left join lateral (select max(extract(epoch from (d.end_time - d.start_time))) as secs
                           from cron.job_run_details d where d.jobid = j.jobid and d.start_time > now() - interval '24 hours') sl on true;
  exception when others then
    v_jobs := '[]'::jsonb;
    v_errors := v_errors || jsonb_build_object('section', 'scheduled jobs', 'error', left(sqlerrm, 200));
  end;

  -- anything whats_installed() does not call OK or INFO
  begin
    select coalesce(jsonb_agg(jsonb_build_object('section', w.section, 'item', w.item, 'status', w.status, 'detail', left(w.detail, 200))), '[]'::jsonb)
      into v_install
      from public.whats_installed() w where w.status not in ('OK', 'INFO');
  exception when others then
    v_install := '[]'::jsonb;
    v_errors := v_errors || jsonb_build_object('section', 'installed check', 'error', left(sqlerrm, 200));
  end;

  -- alerts that are not simply "ok", or that are muted
  select coalesce(jsonb_agg(jsonb_build_object('key', a.alert_key, 'status', a.status, 'since', a.since, 'muted', a.muted) order by a.alert_key), '[]'::jsonb)
    into v_alerts from public.alert_state a where a.status <> 'ok' or a.muted;

  -- calibration, one row per meter (plain-language status from calibration_status)
  begin
    select coalesce(jsonb_agg(jsonb_build_object('station_id', c.station_id, 'status', c.status, 'measured_on', c.measured_on,
                                                 'active_dba', c.active_dba, 'active_dbc', c.active_dbc) order by c.station_id), '[]'::jsonb)
      into v_cal from public.calibration_status c where c.station_id is not null;
  exception when others then
    v_cal := '[]'::jsonb;
    v_errors := v_errors || jsonb_build_object('section', 'calibration', 'error', left(sqlerrm, 200));
  end;

  -- maintenance: the latest entry for each station and item, plus the 15 most recent entries
  select coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'station_id', m.station_id, 'item', m.item, 'done_on', m.done_on,
                                               'interval_days', m.interval_days, 'due_on', m.done_on + m.interval_days, 'notes', m.notes)
                           order by m.station_id nulls last, m.item), '[]'::jsonb)
    into v_maint
    from (select distinct on (coalesce(station_id, ''), item) *
            from public.maintenance_log order by coalesce(station_id, ''), item, done_on desc, id desc) m;

  select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'station_id', r.station_id, 'item', r.item, 'done_on', r.done_on,
                                               'interval_days', r.interval_days, 'notes', r.notes) order by r.done_on desc, r.id desc), '[]'::jsonb)
    into v_recent
    from (select * from public.maintenance_log order by done_on desc, id desc limit 15) r;

  -- Dec 6 2026: the quiet-night drift check (night_baseline.sql). Skipped quietly until that file has been run.
  begin
    if to_regprocedure('public.night_baseline_report()') is not null then
      v_night := public.night_baseline_report();
    end if;
  exception when others then
    v_night := '[]'::jsonb;
    v_errors := v_errors || jsonb_build_object('section', 'night baseline', 'error', left(sqlerrm, 200));
  end;

  return jsonb_build_object(
    'generated_at', now(),
    'temp_warn_c',  v_warn,
    'temp_crit_c',  v_crit,
    'devices',      v_devices,
    'reports',      v_reports,
    'database',     v_db,
    'backup',       v_backup,
    'jobs',         v_jobs,
    'installed_problems', v_install,
    'alerts',       v_alerts,
    'calibration',  v_cal,
    'maintenance',  v_maint,
    'maintenance_recent', v_recent,
    'night_baseline', v_night,
    'section_errors', v_errors
  );
end;
$fn$;

-- Only a signed-in user may call it (and it refuses anyone who is not on the admins list). Never the public key.
revoke all on function public.admin_health() from public, anon;
grant execute on function public.admin_health() to authenticated, service_role;

-- ===== PART 3: check it (run any time; read-only) ===========================================================================
-- In the SQL editor you are not "signed in as an admin", so this call is refused ("admins only"). That is expected: it proves
-- the lock works. The real check is opening the System health tab on the admin page.
--   select public.admin_health();
