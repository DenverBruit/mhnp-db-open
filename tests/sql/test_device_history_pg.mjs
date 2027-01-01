// sql/device_history.sql on a real Postgres (PGlite): npm install @electric-sql/pglite, then  node test_device_history_pg.mjs
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";

const read = f => readFileSync(new URL(`../../sql/${f}`, import.meta.url), "utf8");
const db = new PGlite();
const prevSql = read("devices_sensor_model.sql");
const cols = [...prevSql.matchAll(/^\s+(\w+)\s+= (?:case when p_health \? '\w+' then )?\(?(?:left\()?\(?p_health->>'\w+'(?:, \d+)?\)?(?:::(\w+))?/gm)]
  .map(m => `${m[1]} ${m[2] || "text"}`);
await db.exec(`create role anon; create role authenticated; create role service_role;
  create table public.devices (hardware_serial text primary key, station_id text, last_seen timestamptz, ${cols.join(", ")});
  create function public._device_from_token(t text) returns public.devices language sql as
    $$ select * from public.devices where hardware_serial = t $$;
  create function public.grant_api_access(p regclass) returns void language sql as $$ select $$;
  insert into public.devices (hardware_serial, station_id) values ('pi-a', 'meter-01');`);
const sql = read("device_history.sql");
await db.exec(sql);
await db.exec(sql);                                                    // safe to run again

const seen = h => db.query("select public.device_seen('pi-a', $1::jsonb)", [JSON.stringify(h)]);
const rows = async () => (await db.query("select * from public.device_history order by id")).rows;
assert.equal((await rows()).length, 1, "one starting row, even after a second run");

await seen({ code_version: "aaa1111", sensor_model: null, sensor_uid: null });
await seen({ code_version: "aaa1111", sensor_model: "Oct", sensor_uid: "u1" });
await seen({ code_version: "aaa1111", sensor_model: "Oct", sensor_uid: "u1" });
let r = await rows();
assert.equal(r.length, 3, "an unchanged check-in writes nothing");
await seen({ code_version: "aaa1111", sensor_model: null, sensor_uid: null });   // just restarted, sensor not read yet
assert.equal((await rows()).length, 3);
await seen({ code_version: "bbb2222", sensor_model: "Oct", sensor_uid: "u1", cal_id: 3 });
await seen({ sensor_model: "Oct", sensor_uid: "u1", cal_id: 3 });                // rolled back to code that does not report it
r = await rows();
assert.deepEqual(r.slice(-2).map(x => [x.code_version, Number(x.cal_id)]), [["bbb2222", 3], [null, 3]]);
await db.query("select public.device_seen('pi-a')");                             // bare alive message
assert.equal((await rows()).length, 5);
console.log("device_history.sql: writes only on a change, carries the sensor over a restart, shows unknown code as empty");
