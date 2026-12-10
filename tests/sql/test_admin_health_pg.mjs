// sql/admin_health.sql, Nov 30 2026 additions, run against a REAL Postgres (PGlite, Postgres compiled to WebAssembly):
// db_size_snapshots + take_db_snapshot(), backup_status + record_backup(), and what admin_health() returns for them
// (database.trend, database.retention, backup). The rest of the project's tables are minimal stand-ins with the columns the
// function reads. Needs `npm i @electric-sql/pglite` (set PGLITE to its folder), so run_all.py lists it as skip.
import assert from 'assert';
import fs from 'fs';
import { createRequire } from 'module';
const req = createRequire((process.env.PGLITE || '/tmp/pg') + '/');
const { PGlite } = req('@electric-sql/pglite');

const sql = fs.readFileSync('/MHNP/src/admin_health.sql', 'utf8');
const db = new PGlite();
const q = async (t, p) => (await db.query(t, p)).rows;
const one = async (t, p) => (await q(t, p))[0];

await db.exec(`
  create role anon nologin; create role authenticated nologin; create role service_role nologin;
  grant usage on schema public to anon, authenticated, service_role;
  create schema cron;
  create table cron.job (jobid serial primary key, jobname text, schedule text, command text, active boolean default true);
  create table cron.job_run_details (jobid int, start_time timestamptz, end_time timestamptz, status text, return_message text);
  create function cron.schedule(n text, s text, c text) returns int language sql as $$ insert into cron.job (jobname, schedule, command) values (n, s, c) returning jobid $$;
  create function cron.unschedule(j int) returns boolean language sql as $$ delete from cron.job where jobid = j returning true $$;
  create function public.grant_api_access(t text, p text[] default null) returns void language sql as 'select 1';
  create function public.is_admin() returns boolean language sql as 'select true';
  create function public.whats_installed() returns table(section text, item text, status text, detail text) language sql as $$ select 'x','y','OK','z' $$;
  create table public.alert_settings (temp_warn_c real, temp_crit_c real);
  create table public.alert_state (alert_key text, status text, since timestamptz, muted boolean);
  create table public.stations (id text primary key, is_active boolean);
  create table public.devices (station_id text, hardware_serial text, role text, status text, last_seen timestamptz, cpu_temp_c real, cpu_temp_max_c real,
    throttled_now boolean, throttled_since_boot boolean, booted_at timestamptz, monitor_started_at timestamptz, last_watchdog_at timestamptz,
    last_watchdog_reason text, sensor_power_cycles int, wifi_signal_dbm int, wifi_signal_min_dbm int, cal_source text, cal_dba_applied real);
  create table public.pending_reports (status text, created_at timestamptz, processed_at timestamptz);
  create table public.noise_hourly (station_id text, hour_start timestamptz, readings int, primary key (station_id, hour_start));
  create table public.noise_logs (id bigserial primary key, station_id text, "timestamp" timestamptz, dba real, event_class text, is_exceedance boolean);
  create table public.noise_minute (station_id text, minute_start timestamptz);
  create table public.noise_passes (station_id text, start_at timestamptz);
  create table public.maintenance_dummy (x int);
  create view public.calibration_status as select null::text as station_id, null::text as status, null::date as measured_on, null::real as active_dba, null::real as active_dbc where false;
`);
const run = async () => { await db.exec(sql); };
await run();
await run();   // safe to run again

// -- the job: one 'db-snapshot' at 09:43 UTC, even after running the file twice
const jobs = await q(`select jobname, schedule from cron.job where jobname = 'db-snapshot'`);
assert.strictEqual(jobs.length, 1, 'one db-snapshot job after two runs');
assert.strictEqual(jobs[0].schedule, '43 9 * * *');

// -- the first snapshot is taken by the file, once per Denver day
assert.strictEqual((await one(`select count(*)::int n from public.db_size_snapshots`)).n, 1, 'one snapshot from two runs on the same day');
await db.exec(`select public.take_db_snapshot()`);
assert.strictEqual((await one(`select count(*)::int n from public.db_size_snapshots`)).n, 1, 'a second call the same Denver day keeps the first');
const snap = await one(`select * from public.db_size_snapshots`);
assert(Number(snap.db_bytes) > 0 && snap.table_bytes.noise_logs > 0, 'size and every public table are recorded');

// -- growth: needs a snapshot at least 20 h old (and at most 8 days)
let h = (await one(`select public.admin_health() j`)).j;
assert.strictEqual(h.database.trend.ready, false, 'no estimate until a snapshot is 20 hours old');
await db.exec(`update public.db_size_snapshots set taken_at = now() - interval '19 hours', day = day - 1`);
h = (await one(`select public.admin_health() j`)).j;
assert.strictEqual(h.database.trend.ready, false, '19 hours is not enough');
// 2 days old, and pretend the database was 10 MB smaller and noise_minute 8 MB smaller
await db.exec(`update public.db_size_snapshots set taken_at = now() - interval '2 days',
  db_bytes = db_bytes - 10485760, table_bytes = jsonb_set(table_bytes, '{noise_minute}', to_jsonb((table_bytes->>'noise_minute')::bigint - 8388608))`);
h = (await one(`select public.admin_health() j`)).j;
const tr = h.database.trend;
assert.strictEqual(tr.ready, true);
assert(Math.abs(tr.bytes_per_day - 5242880) < 200000, 'about 5 MB a day, got ' + tr.bytes_per_day);
assert(tr.days_left > 80 && tr.days_left < 110, 'days left = (500 MB - size) / pace, got ' + tr.days_left);
assert.strictEqual(tr.growers[0].name, 'noise_minute', 'the table that grew is listed first');
assert(Math.abs(tr.growers[0].bytes_per_day - 4194304) < 200000);
// an older snapshot than 8 days is not used
await db.exec(`update public.db_size_snapshots set taken_at = now() - interval '9 days'`);
h = (await one(`select public.admin_health() j`)).j;
assert.strictEqual(h.database.trend.ready, false, 'older than 8 days is ignored');
// the oldest usable snapshot wins
await db.exec(`update public.db_size_snapshots set taken_at = now() - interval '2 days'`);
await db.exec(`insert into public.db_size_snapshots (day, taken_at, db_bytes, table_bytes) values (current_date + 5, now() - interval '30 hours', 1, '{}')`);
h = (await one(`select public.admin_health() j`)).j;
assert(Math.abs(h.database.trend.bytes_per_day - 5242880) < 200000, 'the oldest snapshot in the window is the baseline');
await db.exec(`delete from public.db_size_snapshots where db_bytes = 1`);
// a shrinking database gives no days-left
await db.exec(`update public.db_size_snapshots set db_bytes = db_bytes + 200 * 1048576`);
h = (await one(`select public.admin_health() j`)).j;
assert(h.database.trend.bytes_per_day < 0 && h.database.trend.days_left === null, 'shrinking: no days-left');

// -- retention: the routine-oldest lookup ignores loud and exceedance rows
const t = s => `now() - interval '${s}'`;
await db.exec(`
  insert into public.noise_logs (station_id, "timestamp", dba, event_class, is_exceedance) values
    ('m', ${t('100 hours')}, 90, 'A', false),      -- an event: older, but not a routine reading
    ('m', ${t('99 hours')}, 60, null, true),       -- an exceedance row
    ('m', ${t('98 hours')}, 87, null, false),      -- loud by level
    ('m', ${t('91 hours')}, 55, null, false),      -- the oldest ROUTINE reading
    ('m', ${t('2 hours')}, 58, null, false);
  insert into public.noise_minute values ('m', ${t('20 days')});
  insert into public.noise_passes values ('m', ${t('10 days')});
  insert into public.noise_hourly values ('m', ${t('30 days')}, 240);
`);
h = (await one(`select public.admin_health() j`)).j;
const ret = Object.fromEntries(h.database.retention.map(r => [r.key, r]));
const hoursAgo = iso => (Date.now() - Date.parse(iso)) / 3600000;
assert(Math.abs(hoursAgo(ret.routine.oldest_at) - 91) < 0.2, 'routine readings: the 91 h one, not the older events');
assert.strictEqual(ret.routine.keep_hours, 72);
assert(Math.abs(hoursAgo(ret.events.oldest_at) - 100) < 0.2, 'events go back 100 h');
assert(Math.abs(hoursAgo(ret.minute.oldest_at) - 480) < 0.2 && Math.abs(hoursAgo(ret.passes.oldest_at) - 240) < 0.2 && Math.abs(hoursAgo(ret.hourly.oldest_at) - 720) < 0.2);
assert.strictEqual(h.database.retention.length, 5);
assert.strictEqual(ret.events.keep_hours, null, 'only routine readings have a rule');

// -- backup: not checked in, then ok, then a failure keeps the last good time
assert.deepStrictEqual(h.backup, { checked_in: false }, 'before the first check-in');
await db.exec(`select public.record_backup(true, 52428800, 'ok')`);
h = (await one(`select public.admin_health() j`)).j;
assert(h.backup.checked_in && h.backup.last_ok === true && h.backup.last_bytes === 52428800 && h.backup.last_ok_at, 'a good backup');
const goodAt = h.backup.last_ok_at;
await db.exec(`select pg_sleep(0.05); select public.record_backup(false, null, 'dump failed')`);
h = (await one(`select public.admin_health() j`)).j;
assert.strictEqual(h.backup.last_ok, false);
assert.strictEqual(h.backup.last_ok_at, goodAt, 'a failure keeps the last good time');
assert.strictEqual(h.backup.last_bytes, 52428800, 'and the last good size');
assert.strictEqual(h.backup.last_note, 'dump failed');
assert.strictEqual((await one(`select count(*)::int n from public.backup_status`)).n, 1, 'always one row');
await db.exec(`select public.record_backup(true, 7, repeat('x', 500))`);
assert.strictEqual((await one(`select length(last_note) n from public.backup_status`)).n, 300, 'notes are cut to 300 characters');

// -- who may do what: the public key and signed-in users cannot report a backup, snapshot, or read the new tables
const denied = async (role, stmt) => {
  await db.exec(`set role ${role}`);
  try { await db.exec(stmt); } catch (e) { await db.exec('reset role'); return /permission denied/.test(e.message); }
  await db.exec('reset role'); return false;
};
for (const role of ['anon', 'authenticated']) {
  assert(await denied(role, `select public.record_backup(true, 1)`), role + ' cannot call record_backup');
  assert(await denied(role, `select public.take_db_snapshot()`), role + ' cannot call take_db_snapshot');
  assert(await denied(role, `select * from public.backup_status`), role + ' cannot read backup_status');
  assert(await denied(role, `select * from public.db_size_snapshots`), role + ' cannot read db_size_snapshots');
}
await db.exec(`set role service_role; select public.record_backup(true, 2); reset role;`);   // the secret key can

// -- one broken section is reported, not hidden: drop a table and ask again
await db.exec(`drop table public.noise_passes`);
h = (await one(`select public.admin_health() j`)).j;
assert(h.section_errors.some(e => e.section === 'data kept'), 'the missing table is named in section_errors');
assert(h.database.retention.length === 0 && h.backup.checked_in === true, 'the other sections still work');
await db.exec(`drop table public.backup_status cascade`);
h = (await one(`select public.admin_health() j`)).j;
assert(h.section_errors.some(e => e.section === 'backup') && h.backup.checked_in === false, 'a missing backup_status is reported');

console.log('admin health db (real Postgres): snapshots, growth, retention, backup check-in, permissions OK');

// -- scheduled jobs: how long the last run took, and the slowest run in the past 24 hours (Dec 10 2026)
await db.exec(`
  insert into cron.job (jobname, schedule) values ('slow-one', '7 * * * *'), ('never-run', '9 * * * *');
  insert into cron.job_run_details (jobid, start_time, end_time, status, return_message)
    select jobid, now() - interval '30 hours', now() - interval '30 hours' + interval '200 seconds', 'succeeded', 'old' from cron.job where jobname = 'slow-one';
  insert into cron.job_run_details (jobid, start_time, end_time, status, return_message)
    select jobid, now() - interval '3 hours', now() - interval '3 hours' + interval '45.4 seconds', 'succeeded', 'ok' from cron.job where jobname = 'slow-one';
  insert into cron.job_run_details (jobid, start_time, end_time, status, return_message)
    select jobid, now() - interval '1 hour', now() - interval '1 hour' + interval '2.2 seconds', 'succeeded', 'ok' from cron.job where jobname = 'slow-one';
`);
h = (await one(`select public.admin_health() j`)).j;
const slow = h.jobs.find(j => j.name === 'slow-one'), idle = h.jobs.find(j => j.name === 'never-run');
assert.strictEqual(Number(slow.last_secs), 2.2, 'the last run took 2.2 s');
assert.strictEqual(Number(slow.slowest_24h_secs), 45.4, 'the slowest run in 24 h is 45.4 s (the 200 s run is older than a day)');
assert(idle.last_secs === null && idle.slowest_24h_secs === null, 'a job that never ran has no times');
