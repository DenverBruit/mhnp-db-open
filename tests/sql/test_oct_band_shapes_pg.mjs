// sql/oct_band_shapes.sql run against a REAL Postgres (PGlite): the three groups and their order, rumble reading the bands at the
// bass peak and the others at the dBA peak, medians and the middle 50%, the 20-pass floor, the day window, the start date (passes
// before the membrane fix left out), passes in wind/rain slots left out, the first and last day, passes without bands left out,
// 27 rows per group, safe to run twice, and anon allowed to call it. Needs `npm i @electric-sql/pglite` (set PGLITE to its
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
  -- stand-ins for speedup.sql: the 15-minute slot, the set-aside table and the lookup every count uses
  create table public.weather_aside (station_id text, slot_start timestamptz, reason text);
  create function public.weather_slot_of(t timestamptz) returns timestamptz language sql immutable as
    $$ select to_timestamp(floor(extract(epoch from t) / 900) * 900) $$;
  create function public.in_weather_set_aside(p_station text, p_ts timestamptz) returns boolean language sql stable as
    $$ select exists (select 1 from public.weather_aside a where a.station_id = p_station and a.slot_start = public.weather_slot_of(p_ts)) $$;
`);
const sql = fs.readFileSync('/MHNP/src/oct_band_shapes.sql', 'utf8');
await db.exec(sql);
await db.exec(sql);   // idempotent: the drop and re-create must work a second time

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
await add(3, { dba: 88, dbc: 106, dba_at_dbc: 86 }, '200 days');            // rumble, outside a 90-day window (and before the start date)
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

r = await q(`select * from public.band_shapes(365) order by grp, band`);       // wide window, default start date: the 200-day-old passes are before the membrane fix
assert.strictEqual(r.find(x => x.grp === 'rumble').n_passes, 25);
r = await q(`select * from public.band_shapes(365, '-infinity') order by grp, band`);   // no start date: the 3 old rumble passes join the 25
assert.strictEqual(r.find(x => x.grp === 'rumble').n_passes, 28);
r = await q(`select * from public.band_shapes(0)`);                           // out of range means 90 days
assert.strictEqual(r.find(x => x.grp === 'rumble').n_passes, 25);
r = await q(`select * from public.band_shapes()`);
assert.strictEqual(r.length, 54);

// first and last day: Denver days of the earliest and latest pass in the group, as dates
r = await q(`select distinct first_day::text f, last_day::text l from public.band_shapes(90) where grp = 'rumble'`);
assert.strictEqual(r.length, 1);
assert.strictEqual(r[0].f, r[0].l, 'all test rumbles were added about a day ago, within a few minutes');
assert.match(r[0].f, /^\d{4}-\d{2}-\d{2}$/);
r = await q(`select distinct first_day::text f, last_day::text l from public.band_shapes(365, '-infinity') where grp = 'rumble'`);
assert(r[0].f < r[0].l, 'with the old passes included the range widens to 200 days');

// the start date: a pass before p_since is left out, one after it is in
const cut = new Date(Date.now() - 36 * 3600e3).toISOString();                  // 36 hours ago
r = await q(`select max(n_passes)::int n from public.band_shapes(90, $1) where grp = 'rumble'`, [cut]);
assert.strictEqual(r[0].n, 25, 'passes a day ago are after a start 36 hours ago');
r = await q(`select count(*)::int n from public.band_shapes(90, now() - interval '12 hours') where grp = 'rumble'`);
assert.strictEqual(r[0].n, 0, 'a start date after every pass leaves nothing');

// wind and rain: passes in a slot set aside are left out, so a group can fall under its 20-pass floor
await db.exec(`insert into public.weather_aside select p.station_id, public.weather_slot_of(p.start_at), 'wind'
               from public.noise_passes p where p.max_dba = 90 and p.station_id = 's1' group by 1, 2`);
r = await q(`select max(n_passes)::int n from public.band_shapes(90) where grp = 'dba'`);
assert.strictEqual(r[0].n, 20, 'the 10 dba passes of station s1 are in set-aside slots and gone: ' + JSON.stringify(r));
await db.exec(`truncate public.weather_aside`);
r = await q(`select max(n_passes)::int n from public.band_shapes(90) where grp = 'dba'`);
assert.strictEqual(r[0].n, 30, 'with nothing set aside all 30 are back');

await add(10, { dba: 78, dbc: 86, dba_at_dbc: 80 });                        // now 20 'rest' passes: the floor is met
r = await q(`select * from public.band_shapes(90) where grp = 'rest'`);
assert.strictEqual(r.length, 27);
assert.strictEqual(r[0].n_passes, 20);

// asking for one group gives that group only, with the same numbers as asking for all three
const all3 = await q(`select grp, band, n_passes, median from public.band_shapes(90) where grp = 'rest' order by band`);
const one = await q(`select grp, band, n_passes, median from public.band_shapes(90, '2026-12-18 07:00:00+00', array['rest']) order by band`);
assert.deepStrictEqual(one, all3, 'p_groups = rest returns exactly the rest rows');
assert.strictEqual((await q(`select count(*)::int n from public.band_shapes(90, null, array['nothing'])`))[0].n, 0);
await db.exec('grant select on public.noise_passes to anon, authenticated');   // as in passes.sql
await db.exec('grant select on public.weather_aside to anon, authenticated');  // as in speedup.sql
await db.exec(`set role anon`);
assert.strictEqual((await q(`select count(*)::int n from public.band_shapes(90)`))[0].n, 81);
console.log('oct_band_shapes.sql on real Postgres: groups, bands at the right peak, medians and quartiles, 20-pass floor, day window, start date, wind/rain set-aside, first/last day, anon can call it');
