// sql/oct_band_shapes.sql run against a REAL Postgres (PGlite): the three groups and their order, rumble reading the bands at the
// bass peak and the others at the dBA peak, medians and the middle 50%, the 20-pass floor, the day window, passes without bands
// left out, 27 rows per group, safe to run twice, and anon allowed to call it. Needs `npm i @electric-sql/pglite` (set PGLITE to its
// folder), so run_all.py lists it as skip.
import assert from 'assert';
import fs from 'fs';
import { createRequire } from 'module';
const req = createRequire((process.env.PGLITE || '/tmp/pg') + '/');
const { PGlite } = req('@electric-sql/pglite');

const db = new PGlite();
const q = async (t, p) => (await db.query(t, p)).rows;
await db.exec(`
  create role anon nologin; create role authenticated nologin; create role service_role nologin;
  create table public.noise_passes (station_id text, start_at timestamptz, max_dba real, max_dbc real, dba_at_max_dbc real,
    bands_at_max_dba jsonb, bands_at_max_dbc jsonb, primary key (station_id, start_at));
`);
const sql = fs.readFileSync('/MHNP/src/oct_band_shapes.sql', 'utf8');
await db.exec(sql);
await db.exec(sql);

const arr = (base) => JSON.stringify(Array.from({ length: 27 }, (_, i) => base + i));
let n = 0;
const add = async (count, f, ago = '1 day') => {
  for (let i = 0; i < count; i++) {
    n++;
    await db.query(`insert into public.noise_passes values ($1, now() - $2::interval - ($3 || ' seconds')::interval, $4, $5, $6, $7::jsonb, $8::jsonb)`,
      ['s' + (n % 3), ago, String(n), f.dba, f.dbc, f.dba_at_dbc, f.bandsA ?? arr(50), f.bandsC ?? arr(70)]);
  }
};
await add(25, { dba: 88, dbc: 106, dba_at_dbc: 86 });                       // rumble: gap 20 at the bass peak
await add(30, { dba: 90, dbc: 98, dba_at_dbc: 92 });                        // dba: 90 dBA, gap only 6
await add(10, { dba: 78, dbc: 86, dba_at_dbc: 80 });                        // rest, but under the floor of 20
await add(3, { dba: 88, dbc: 106, dba_at_dbc: 86 }, '200 days');            // rumble, outside a 90-day window
await db.query(`insert into public.noise_passes values ('s0', now() - interval '2 days', 90, 110, 85, null, null)`);   // no bands

let r = await q(`select * from public.band_shapes(90) order by grp, band`);
assert.deepStrictEqual([...new Set(r.map(x => x.grp))], ['dba', 'rumble']);
assert.strictEqual(r.filter(x => x.grp === 'dba').length, 27);
assert.strictEqual(r.filter(x => x.grp === 'rumble').length, 27);
const rum = r.filter(x => x.grp === 'rumble'), dba = r.filter(x => x.grp === 'dba');
assert.strictEqual(rum[0].n_passes, 25);
assert.strictEqual(dba[0].n_passes, 30);
assert.deepStrictEqual(rum.map(x => x.hz).slice(0, 4), [20, 25, 31.5, 40]);
assert.strictEqual(rum[26].hz, 8000);
assert.strictEqual(rum[0].median, 70);          // rumble reads the bands at the bass peak
assert.strictEqual(rum[26].median, 96);
assert.strictEqual(dba[0].median, 50);          // dba reads the bands at the dBA peak
assert.strictEqual(rum[5].p25, 75);
assert.strictEqual(rum[5].p75, 75);
assert(!r.some(x => x.grp === 'rest'));         // 10 passes: under the floor

r = await q(`select * from public.band_shapes(365) order by grp, band`);       // wide window: 3 old rumble passes join the 25
assert.strictEqual(r.find(x => x.grp === 'rumble').n_passes, 28);
r = await q(`select * from public.band_shapes(0)`);                           // out of range means 90 days
assert.strictEqual(r.find(x => x.grp === 'rumble').n_passes, 25);
r = await q(`select * from public.band_shapes()`);
assert.strictEqual(r.length, 54);

await add(10, { dba: 78, dbc: 86, dba_at_dbc: 80 });                        // now 20 'rest' passes: the floor is met
r = await q(`select * from public.band_shapes(90) where grp = 'rest'`);
assert.strictEqual(r.length, 27);
assert.strictEqual(r[0].n_passes, 20);

await db.exec('grant select on public.noise_passes to anon, authenticated');   // as in passes.sql
await db.exec(`set role anon`);
assert.strictEqual((await q(`select count(*)::int n from public.band_shapes(90)`))[0].n, 81);
console.log('oct_band_shapes.sql on real Postgres: groups, bands at the right peak, medians and quartiles, 20-pass floor, day window, anon can call it');
