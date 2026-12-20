// sql/pass_pulse.sql run against a REAL Postgres (PGlite): the five pulse columns, device_push_passes() storing good pulse numbers
// with a pass, storing bad ones as null without refusing the pass, still storing the band series and the peak bands, copies ignored.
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
  create function public.grant_api_access(t text, p text[] default '{}') returns void language plpgsql as $$ begin execute format('grant select on %s to anon, authenticated', t); end $$;   -- stand-in for the live one
  create function public._device_from_token(t text) returns public.devices language sql as $$ select ('bench-zero', 'serial-1')::public.devices $$;
  create table public.noise_passes (station_id text, start_at timestamptz, peak_at timestamptz, max_dba real, dbc_at_max_dba real,
    max_dbc real, dba_at_max_dbc real, duration_s real, seconds smallint, lae real, lce real, base_dba real, base_dbc real,
    is_event boolean, ended text, max_dbz real, lze real, primary key (station_id, start_at));
`);
await db.exec(fs.readFileSync('/MHNP/src/oct_bands.sql', 'utf8'));
await db.exec(fs.readFileSync('/MHNP/src/oct_band_series.sql', 'utf8'));
const sql = fs.readFileSync('/MHNP/src/pass_pulse.sql', 'utf8');
await db.exec(sql);
await db.exec(sql);   // safe to run twice

const spec = Array.from({ length: 57 }, (_, i) => Math.round(i * 0.1 * 10) / 10);
const reading = (qs, base) => [qs, ...Array.from({ length: 27 }, (_, i) => base + i + 0.5)];
const pass = (t, extra) => ({ start_at: t, peak_at: t, max_dba: 86, dbc_at_max_dba: 95, max_dbc: 100, dba_at_max_dbc: 90,
  duration_s: 3, seconds: 3, lae: 95, lce: 105, base_dba: 55, base_dbc: 65, is_event: true, ended: 'quiet', ...extra });
const push = async (rows) => (await q('select public.device_push_passes($1, $2::jsonb) as n', ['tok', JSON.stringify(rows)]))[0].n;
const row = async (t) => (await q(`select * from public.noise_passes where start_at = $1`, [t]))[0];
const good = { pulse_hz: 6.25, pulse_db: 4.5, pulse_share: 0.62, pulse_s: 7.5, pulse_spec: spec };

// 1. good pulse numbers are stored as given, next to the band series and the peak bands
const peak = Array.from({ length: 27 }, (_, i) => 40 + i + 0.5);
assert.strictEqual(await push([pass('2026-12-19T20:00:00Z', { ...good, bands_at_max_dba: peak, max_dbz: 108, bands_series: [reading(0, 20), reading(1, 21)] })]), 1);
let r = await row('2026-12-19T20:00:00Z');
assert.deepStrictEqual([r.pulse_hz, r.pulse_db, r.pulse_share, r.pulse_s], [6.25, 4.5, 0.62, 7.5]);
assert.deepStrictEqual(r.pulse_spec, spec); assert.deepStrictEqual(r.bands_at_max_dba, peak); assert.strictEqual(r.max_dbz, 108);
assert.strictEqual((await q(`select count(*)::int n from public.noise_pass_series where start_at = '2026-12-19T20:00:00Z'`))[0].n, 1);
// 2. a pass without pulse numbers stores nulls
assert.strictEqual(await push([pass('2026-12-19T20:01:00Z')]), 1);
r = await row('2026-12-19T20:01:00Z');
assert.deepStrictEqual([r.pulse_hz, r.pulse_db, r.pulse_share, r.pulse_s, r.pulse_spec], [null, null, null, null, null]);
// 3. bad pulse numbers are stored as null, never a reason to refuse the pass
assert.strictEqual(await push([
  pass('2026-12-19T20:02:00Z', { ...good, pulse_hz: 500 }), pass('2026-12-19T20:03:00Z', { ...good, pulse_share: 1.5 }),
  pass('2026-12-19T20:04:00Z', { ...good, pulse_db: -3 }), pass('2026-12-19T20:05:00Z', { ...good, pulse_s: 9000 }),
  pass('2026-12-19T20:06:00Z', { ...good, pulse_spec: spec.slice(1) }), pass('2026-12-19T20:07:00Z', { ...good, pulse_spec: [...spec.slice(1), 250] }),
  pass('2026-12-19T20:08:00Z', { ...good, pulse_spec: 'nope' })]), 7);
r = await row('2026-12-19T20:02:00Z'); assert.strictEqual(r.pulse_hz, null); assert.strictEqual(r.pulse_db, 4.5);
r = await row('2026-12-19T20:03:00Z'); assert.strictEqual(r.pulse_share, null);
r = await row('2026-12-19T20:04:00Z'); assert.strictEqual(r.pulse_db, null);
r = await row('2026-12-19T20:05:00Z'); assert.strictEqual(r.pulse_s, null);
for (const t of ['20:06', '20:07', '20:08']) { r = await row(`2026-12-19T${t}:00Z`); assert.strictEqual(r.pulse_spec, null); assert.strictEqual(r.pulse_hz, 6.25); }
// 4. a pass the old checks refuse stores nothing; a copy of a stored pass changes nothing
assert.strictEqual(await push([pass('2026-12-19T20:09:00Z', { ...good, max_dba: 200 })]), 0);
assert.strictEqual(await push([pass('2026-12-19T20:00:00Z', { ...good, pulse_hz: 12 })]), 0);
assert.strictEqual((await row('2026-12-19T20:00:00Z')).pulse_hz, 6.25);
// 5. the check function is not callable by the public roles
for (const role of ['anon', 'authenticated'])
  assert.strictEqual((await q(`select has_function_privilege($1, 'public._clean_pulse_spec(jsonb)', 'execute') as ok`, [role]))[0].ok, false, role);
console.log('pass_pulse.sql on Postgres: pulse numbers stored with the pass, bad ones null, earlier columns and series still stored, copies ignored');
