// sql/oct_bands.sql run against a REAL Postgres (PGlite): the two new noise_passes columns, device_push_passes() storing a good
// set of 27 bands, nulling a bad set without refusing the row, keeping every earlier column (dBZ included), and ignoring copies.
// Needs `npm i @electric-sql/pglite` (set PGLITE to its folder), so run_all.py lists it as skip.
import assert from 'assert';
import fs from 'fs';
import { createRequire } from 'module';
const req = createRequire((process.env.PGLITE || '/tmp/pg') + '/');
const { PGlite } = req('@electric-sql/pglite');

const sql = fs.readFileSync('/MHNP/src/oct_bands.sql', 'utf8');
const db = new PGlite();
const q = async (t, p) => (await db.query(t, p)).rows;

await db.exec(`
  create role anon nologin; create role authenticated nologin; create role service_role nologin;
  create table public.devices (station_id text, hardware_serial text);
  create function public._device_from_token(t text) returns public.devices language sql as $$ select ('bench-zero', 'serial-1')::public.devices $$;
  create table public.noise_passes (station_id text, start_at timestamptz, peak_at timestamptz, max_dba real, dbc_at_max_dba real,
    max_dbc real, dba_at_max_dbc real, duration_s real, seconds smallint, lae real, lce real, base_dba real, base_dbc real,
    is_event boolean, ended text, max_dbz real, lze real, primary key (station_id, start_at));
`);
await db.exec(sql);
await db.exec(sql);   // safe to run twice

const cols = (await q(`select column_name, data_type from information_schema.columns where table_name = 'noise_passes'`))
  .reduce((m, r) => (m[r.column_name] = r.data_type, m), {});
assert.strictEqual(cols.bands_at_max_dba, 'jsonb');
assert.strictEqual(cols.bands_at_max_dbc, 'jsonb');

const bands = (base) => Array.from({ length: 27 }, (_, i) => base + i + 0.5);
const pass = (t, extra) => ({ start_at: t, peak_at: t, max_dba: 86, dbc_at_max_dba: 95, max_dbc: 100, dba_at_max_dbc: 90,
  duration_s: 3, seconds: 3, lae: 95, lce: 105, base_dba: 55, base_dbc: 65, is_event: true, ended: 'quiet', max_dbz: 108, lze: 112, ...extra });
const push = async (rows) => (await q('select public.device_push_passes($1, $2::jsonb) as n', ['tok', JSON.stringify(rows)]))[0].n;

// 1. a good set is stored as given, with dBZ untouched
assert.strictEqual(await push([pass('2026-12-05T20:00:00Z', { bands_at_max_dba: bands(20), bands_at_max_dbc: bands(30) })]), 1);
let r = (await q(`select * from public.noise_passes where start_at = '2026-12-05T20:00:00Z'`))[0];
assert.deepStrictEqual(r.bands_at_max_dba, bands(20));
assert.deepStrictEqual(r.bands_at_max_dbc, bands(30));
assert.strictEqual(r.max_dbz, 108);

// 2. bad sets (wrong length, a non-number, out of range, not an array) become null, and the row is still stored
const bad = [bands(20).slice(0, 26), [...bands(20).slice(0, 26), 'x'], [...bands(20).slice(0, 26), 161], [...bands(20).slice(0, 26), -1], { a: 1 }, 'text', 5];
const rows = bad.map((b, i) => pass(`2026-12-05T21:0${i}:00Z`, { bands_at_max_dba: b, bands_at_max_dbc: bands(30) }));
assert.strictEqual(await push(rows), bad.length);
for (let i = 0; i < bad.length; i++) {
  r = (await q(`select * from public.noise_passes where start_at = $1`, [`2026-12-05T21:0${i}:00Z`]))[0];
  assert.strictEqual(r.bands_at_max_dba, null, 'bad set ' + i);
  assert.deepStrictEqual(r.bands_at_max_dbc, bands(30));   // the good set beside it is kept
}

// 3. a pass from a legacy sensor or an older Pi (no band keys) stores nulls, nothing else changes
assert.strictEqual(await push([pass('2026-12-05T22:00:00Z')]), 1);
r = (await q(`select * from public.noise_passes where start_at = '2026-12-05T22:00:00Z'`))[0];
assert.strictEqual(r.bands_at_max_dba, null); assert.strictEqual(r.bands_at_max_dbc, null); assert.strictEqual(r.max_dbc, 100);

// 4. a copy of a stored pass is ignored (the first upload wins)
assert.strictEqual(await push([pass('2026-12-05T20:00:00Z', { bands_at_max_dba: bands(40) })]), 0);
r = (await q(`select * from public.noise_passes where start_at = '2026-12-05T20:00:00Z'`))[0];
assert.deepStrictEqual(r.bands_at_max_dba, bands(20));

// 5. the helper is not callable by the public roles
const g = await q(`select has_function_privilege('anon', 'public._clean_bands(jsonb)', 'execute') as a`);
assert.strictEqual(g[0].a, false);
console.log('oct_bands.sql on real Postgres: columns, good set stored, bad sets nulled, copies ignored');
