// sql/pass_pulse_peak.sql run against a REAL Postgres (PGlite): the pulse_peak column, device_push_passes() storing a good window with a pass,
// storing bad ones as null without refusing the pass, and still storing the earlier pulse numbers and the band series.
// Needs `npm i @electric-sql/pglite` (set PGLITE to its folder), so run_all.py lists it as skip.
import assert from 'assert';
import fs from 'fs';
import { createRequire } from 'module';
const req = createRequire((process.env.PGLITE || '/tmp/pg') + '/');
const { PGlite } = req('@electric-sql/pglite');

const db = new PGlite();
const q = async (t, p) => (await db.query(t, p)).rows;
await db.exec(`
  create role anon nologin; create role authenticated nologin; create role service_role nologin;
  create table public.devices (station_id text, hardware_serial text);
  create function public.grant_api_access(t text, p text[] default '{}') returns void language plpgsql as $$ begin execute format('grant select on %s to anon, authenticated', t); end $$;
  create function public._device_from_token(t text) returns public.devices language sql as $$ select ('bench-zero', 'serial-1')::public.devices $$;
  create table public.noise_passes (station_id text, start_at timestamptz, peak_at timestamptz, max_dba real, dbc_at_max_dba real,
    max_dbc real, dba_at_max_dbc real, duration_s real, seconds smallint, lae real, lce real, base_dba real, base_dbc real,
    is_event boolean, ended text, max_dbz real, lze real, primary key (station_id, start_at));
`);
for (const f of ['oct_bands', 'oct_band_series', 'pass_pulse']) await db.exec(fs.readFileSync(`/MHNP/src/${f}.sql`, 'utf8'));
const sql = fs.readFileSync('/MHNP/src/pass_pulse_peak.sql', 'utf8');
await db.exec(sql);
await db.exec(sql);   // safe to run twice

const win = (n = 160, extra = {}) => ({ from_s: 3.25, ms: Array.from({ length: n }, (_, i) => i * 25), db: Array.from({ length: n }, (_, i) => 70 + (i % 5) * 0.5), ...extra });
const spec = Array.from({ length: 57 }, (_, i) => i * 0.1);
const reading = (qs, base) => [qs, ...Array.from({ length: 27 }, (_, i) => base + i + 0.5)];
const pass = (t, extra) => ({ start_at: t, peak_at: t, max_dba: 86, dbc_at_max_dba: 95, max_dbc: 100, dba_at_max_dbc: 90,
  duration_s: 3, seconds: 3, lae: 95, lce: 105, base_dba: 55, base_dbc: 65, is_event: true, ended: 'quiet', ...extra });
const push = async (rows) => (await q('select public.device_push_passes($1, $2::jsonb) as n', ['tok', JSON.stringify(rows)]))[0].n;
const row = async (t) => (await q(`select * from public.noise_passes where start_at = $1`, [t]))[0];

// 1. a good window is stored as given, next to the earlier pulse numbers and the band series
const good = win();
assert.strictEqual(await push([pass('2026-12-19T22:00:00Z', { pulse_hz: 6.25, pulse_db: 4.5, pulse_share: 0.62, pulse_s: 7.5, pulse_spec: spec, pulse_peak: good, bands_series: [reading(0, 20), reading(1, 21)] })]), 1);
let r = await row('2026-12-19T22:00:00Z');
assert.deepStrictEqual(r.pulse_peak, good); assert.strictEqual(r.pulse_hz, 6.25); assert.deepStrictEqual(r.pulse_spec, spec);
assert.strictEqual((await q(`select count(*)::int n from public.noise_pass_series where start_at = '2026-12-19T22:00:00Z'`))[0].n, 1);
// 2. no window: null
assert.strictEqual(await push([pass('2026-12-19T22:01:00Z')]), 1);
assert.strictEqual((await row('2026-12-19T22:01:00Z')).pulse_peak, null);
// 3. bad windows are stored as null, never a reason to refuse the pass (and the other pulse numbers survive)
const bad = [win(10), win(401), { ...win(), db: win().db.slice(1) }, win(160, { from_s: 700 }), win(160, { from_s: 'x' }),
  { ...win(), ms: win().ms.map((v, i) => (i === 5 ? 0 : v)) },           // not in time order
  { ...win(), ms: win().ms.map((v, i) => (i === 3 ? 12.5 : v)) },        // not a whole number of ms
  { ...win(), ms: win().ms.map((v, i) => (i === 3 ? 20000 : v)) },       // over 10 s
  { ...win(), db: win().db.map((v, i) => (i === 3 ? 200 : v)) },         // 200 dB
  { ...win(), db: win().db.map((v, i) => (i === 3 ? 'x' : v)) }, 'nope', [1, 2, 3], { ms: [], db: [] }];
const rows = bad.map((b, i) => pass(`2026-12-19T22:${String(10 + i).padStart(2, '0')}:00Z`, { pulse_hz: 6.25, pulse_peak: b }));
assert.strictEqual(await push(rows), bad.length);
for (let i = 0; i < bad.length; i++) { r = await row(`2026-12-19T22:${String(10 + i).padStart(2, '0')}:00Z`); assert.strictEqual(r.pulse_peak, null, `bad window ${i}`); assert.strictEqual(r.pulse_hz, 6.25); }
// 4. the limits themselves are accepted: 20 and 400 readings
assert.strictEqual(await push([pass('2026-12-19T23:00:00Z', { pulse_peak: win(20) }), pass('2026-12-19T23:01:00Z', { pulse_peak: win(400) })]), 2);
assert.strictEqual((await row('2026-12-19T23:00:00Z')).pulse_peak.ms.length, 20); assert.strictEqual((await row('2026-12-19T23:01:00Z')).pulse_peak.ms.length, 400);
// 5. a copy of a stored pass changes nothing; the check function is not callable by the public roles
assert.strictEqual(await push([pass('2026-12-19T22:00:00Z', { pulse_peak: win(30) })]), 0);
assert.strictEqual((await row('2026-12-19T22:00:00Z')).pulse_peak.ms.length, 160);
for (const role of ['anon', 'authenticated'])
  assert.strictEqual((await q(`select has_function_privilege($1, 'public._clean_pulse_peak(jsonb)', 'execute') as ok`, [role]))[0].ok, false, role);
console.log('pass_pulse_peak.sql on Postgres: window stored with the pass, bad ones null, earlier columns and series still stored, copies ignored');
