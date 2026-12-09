// sql/oct_band_series.sql run against a REAL Postgres (PGlite): the public read-only table and view, device_push_passes() storing a good
// band series next to its pass, dropping a bad series without refusing the pass, no series for a refused pass, copies ignored
// (a copy only fills a missing series), the view unpacking readings by time and frequency, delete cascade, and read-only API access.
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
const sql = fs.readFileSync('/MHNP/src/oct_band_series.sql', 'utf8');
await db.exec(sql);
await db.exec(sql);   // safe to run twice

const reading = (qs, base) => [qs, ...Array.from({ length: 27 }, (_, i) => base + i + 0.5)];
const pass = (t, extra) => ({ start_at: t, peak_at: t, max_dba: 86, dbc_at_max_dba: 95, max_dbc: 100, dba_at_max_dbc: 90,
  duration_s: 3, seconds: 3, lae: 95, lce: 105, base_dba: 55, base_dbc: 65, is_event: true, ended: 'quiet', ...extra });
const push = async (rows) => (await q('select public.device_push_passes($1, $2::jsonb) as n', ['tok', JSON.stringify(rows)]))[0].n;
const series = async (t) => (await q(`select readings from public.noise_pass_series where start_at = $1`, [t]))[0]?.readings;

// 1. a good series is stored as given, next to its pass
const good = [reading(0, 20), reading(1, 21), reading(3, 22)];
assert.strictEqual(await push([pass('2026-12-05T20:00:00Z', { bands_series: good })]), 1);
assert.deepStrictEqual(await series('2026-12-05T20:00:00Z'), good);
// 2. a pass without a series stores no series row; a bad series is dropped, never a reason to refuse the pass
const bad27 = [[0, ...Array(26).fill(50)]];                       // 27 numbers, not 28
const loud = [[0, 200, ...Array(26).fill(50)]];                   // a level of 200 dB
const frac = [[0.5, ...Array(27).fill(50)]];                      // q not a whole number
const text = [[0, 'x', ...Array(26).fill(50)]];
assert.strictEqual(await push([pass('2026-12-05T20:01:00Z'), pass('2026-12-05T20:02:00Z', { bands_series: bad27 }),
  pass('2026-12-05T20:03:00Z', { bands_series: loud }), pass('2026-12-05T20:04:00Z', { bands_series: frac }),
  pass('2026-12-05T20:05:00Z', { bands_series: text }), pass('2026-12-05T20:06:00Z', { bands_series: 'nope' }),
  pass('2026-12-05T20:07:00Z', { bands_series: [] })]), 7);
assert.strictEqual((await q(`select count(*)::int n from public.noise_pass_series`))[0].n, 1);
// 3. a pass the check refuses stores neither the pass nor its series
assert.strictEqual(await push([pass('2026-12-05T20:08:00Z', { max_dba: 200, bands_series: good })]), 0);
assert.strictEqual((await q(`select count(*)::int n from public.noise_passes where start_at = '2026-12-05T20:08:00Z'`))[0].n, 0);
assert.strictEqual(await series('2026-12-05T20:08:00Z'), undefined);
// 4. a copy changes nothing, except that it fills a series the stored pass lacks
assert.strictEqual(await push([pass('2026-12-05T20:00:00Z', { bands_series: [reading(0, 90)] })]), 0);
assert.deepStrictEqual(await series('2026-12-05T20:00:00Z'), good);
assert.strictEqual(await push([pass('2026-12-05T20:01:00Z', { bands_series: [reading(0, 30)] })]), 0);
assert.deepStrictEqual(await series('2026-12-05T20:01:00Z'), [reading(0, 30)]);
// 5. earlier columns still stored (bands at the peaks too)
const peak = Array.from({ length: 27 }, (_, i) => 40 + i + 0.5);
await push([pass('2026-12-05T20:09:00Z', { bands_at_max_dba: peak, max_dbz: 108, bands_series: good })]);
const r = (await q(`select * from public.noise_passes where start_at = '2026-12-05T20:09:00Z'`))[0];
assert.deepStrictEqual(r.bands_at_max_dba, peak); assert.strictEqual(r.max_dbz, 108);
// 6. the view: readings x bands, t_s in seconds, hz from the band number
const v = await q(`select * from public.noise_pass_series_bands where start_at = '2026-12-05T20:00:00Z' order by t_s, band`);
assert.strictEqual(v.length, 3 * 27);
assert.deepStrictEqual([v[0].t_s, v[0].band, v[0].hz, v[0].level_db], [0, 1, 20, 20.5]);
assert.deepStrictEqual([v[27].t_s, v[27].band, v[27].hz, v[27].level_db], [0.25, 1, 20, 21.5]);
assert.deepStrictEqual([v[80].t_s, v[80].band, v[80].hz, v[80].level_db], [0.75, 27, 8000, 48.5]);
assert.deepStrictEqual((await q(`select hz from public.noise_pass_series_bands where start_at = '2026-12-05T20:00:00Z' and t_s = 0 order by band`)).map(x => x.hz),
  [20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600, 2000, 2500, 3150, 4000, 5000, 6300, 8000]);
// 7. public read-only: the API roles can read the table and the view, and write neither
for (const rel of ['noise_pass_series', 'noise_pass_series_bands'])
  for (const role of ['anon', 'authenticated']) {
    assert.strictEqual((await q(`select has_table_privilege($1, 'public.${rel}', 'select') as ok`, [role]))[0].ok, true, `${role} ${rel}`);
    for (const p of ['insert', 'update', 'delete'])
      assert.strictEqual((await q(`select has_table_privilege($1, 'public.${rel}', '${p}') as ok`, [role]))[0].ok, false, `${role} ${rel} ${p}`);
  }
await db.exec('set role anon');
assert((await q(`select count(*)::int n from public.noise_pass_series_bands`))[0].n > 0);
await db.exec('reset role');
// 8. deleting a pass deletes its series
await db.exec(`delete from public.noise_passes where start_at = '2026-12-05T20:00:00Z'`);
assert.strictEqual(await series('2026-12-05T20:00:00Z'), undefined);
console.log('oct_band_series.sql on Postgres: series stored with its pass, bad series dropped, refused pass has none, copies ignored, view unpacks, public read-only, cascade');
