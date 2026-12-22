# The hourly average (noise_hourly.leq_dba / leq_dbc) comes from the minute summaries, not from noise_logs, checked by running
# sql/noise_logs_retention.sql on a real Postgres. A loud event's extra row in noise_logs must not move the hour's average.
# Needs a throwaway database: PG_TEST_URL="postgresql://..." (its public tables are dropped). Without it the test says so and stops.
import math, os, subprocess, sys
URL = os.environ.get("PG_TEST_URL")
if not URL:
    print("PG_TEST_URL not set: real-Postgres check not run (test_sql_all.py covers the same rule on SQLite)"); sys.exit(0)
def psql(sql):
    r = subprocess.run(["psql", URL, "-X", "-q", "-At", "-v", "ON_ERROR_STOP=1", "-f", "-"], input=sql, capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    return r.stdout.strip()
psql("""
do $$ begin create role anon; exception when duplicate_object then null; end $$;
do $$ begin create role authenticated; exception when duplicate_object then null; end $$;
drop table if exists public.noise_logs, public.noise_hourly, public.noise_minute cascade;
create table public.noise_logs (id bigserial, station_id text, "timestamp" timestamptz, dba real, dbc real, delta real, is_siren boolean, is_exceedance boolean, event_class text);
create table public.noise_minute (station_id text, minute_start timestamptz, n int, laeq real, lceq real);
""")
sql = open("/MHNP/src/noise_logs_retention.sql").read()
psql(sql); psql(sql)                                                     # safe to paste twice
H = "(date_trunc('hour', now() at time zone 'UTC') at time zone 'UTC' - interval '%d hours')"
for st, back, minutes in (("full", 1, 60), ("just-enough", 1, 45), ("thin", 1, 44), ("no-minutes", 1, 0)):
    h = H % back
    psql(f"""insert into noise_logs (station_id, "timestamp", dba, dbc, delta) select '{st}', {h} + g * interval '15 seconds', 65, 75, 10 from generate_series(0, 239) g;
    insert into noise_logs (station_id, "timestamp", dba, dbc, delta, is_exceedance, event_class) values ('{st}', {h} + interval '7 minutes 3 seconds', 98, 100, 2, true, 'A');
    insert into noise_minute select '{st}', {h} + g * interval '1 minute', 240, case when g = 7 then 80 else 65 end, case when g = 7 then null else 75 end from generate_series(0, {minutes} - 1) g;""")
psql(f"insert into noise_minute values ('full', {H % 2} + interval '59 minutes', 240, 99, 99), ('full', {H % 0}, 240, 99, 99);")   # the minutes either side of the hour
psql("select public.rollup_noise_hourly();")
snap = psql("select * from noise_hourly order by 1, 2"); psql("select public.rollup_noise_hourly();")
assert psql("select * from noise_hourly order by 1, 2") == snap, "running it again changes nothing"
got = {r.split("|")[0]: r.split("|")[1:] for r in psql("select station_id, leq_dba, leq_dbc, readings, events, max_dba from noise_hourly").splitlines()}
want = lambda k: 10 * math.log10(((k - 1) * 10 ** 6.5 + 10 ** 8.0) / k)
assert abs(float(got["full"][0]) - want(60)) < 0.01 and abs(float(got["just-enough"][0]) - want(45)) < 0.01, got
assert abs(float(got["full"][1]) - 75) < 0.01, "a minute with no dBC is left out of the dBC average"
assert got["thin"][:2] == ["", ""] and got["no-minutes"][:2] == ["", ""], ("under 45 minutes: no average", got)
assert all(v[2:] == ["241", "1", "98"] for v in got.values()), ("readings, events and the maximum are as before", got)
old = 10 * math.log10((240 * 10 ** 6.5 + 10 ** 9.8) / 241)
print(f"hourly average {float(got['full'][0]):.1f} dBA from the minutes (the old way would have said {old:.1f}); thin hours have none; safe to run twice")
print("HOURLY LEQ OK")
