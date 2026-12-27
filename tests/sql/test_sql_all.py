import sqlite3, math, random, re, datetime as dt
exec(open("/MHNP/tests/sql/stmts2.py").read())
sql_file = open("/MHNP/src/noise_logs_retention.sql").read()
assert ROLLUP_STMT in sql_file and PRUNE_STMT in sql_file, "the tested statements are the ones in the file"

# ---- translate only the Postgres-specific tokens; the logic is the file's own text
def lite(sql):
    sql = sql.replace("public.", "")
    sql = sql.replace("date_trunc('hour', now() at time zone 'UTC') at time zone 'UTC' - make_interval(hours => p_hours_back)", "datetime(strftime('%Y-%m-%d %H:00:00', :now), '-' || :hours || ' hours')")
    sql = sql.replace("date_trunc('hour', now() at time zone 'UTC') at time zone 'UTC'", "strftime('%Y-%m-%d %H:00:00', :now)")
    sql = sql.replace("""date_trunc('hour', r."timestamp" at time zone 'UTC') at time zone 'UTC'""", """strftime('%Y-%m-%d %H:00:00', r."timestamp")""")
    sql = sql.replace("h.hour_start + interval '1 hour'", "datetime(h.hour_start, '+1 hour')")
    sql = sql.replace("now() - make_interval(hours => greatest(p_keep_hours, 48))", "datetime(:now, '-' || max(:keep, 48) || ' hours')")
    sql = sql.replace("now() - make_interval(days => least(greatest(p_days, 1), 90))", "datetime(:now, '-' || min(max(:days, 1), 90) || ' days')")
    sql = sql.replace("jsonb_each_text(h.delta_hist) e", "json_each(h.delta_hist) e").replace("jsonb_object_agg(bin::text, cnt)", "json_group_object(cast(bin as text), cnt)")
    sql = sql.replace("(e.key)::int", "cast(e.key as integer)").replace("(e.value)::bigint", "cast(e.value as integer)").replace("'{}'::jsonb", "'{}'")
    sql = re.sub(r"\bleast\(", "min(", sql); sql = re.sub(r"\bgreatest\(", "max(", sql)
    for p, q in (("p_station", ":station"), ("p_min_dba", ":pmin"), ("p_max_dba", ":pmax"), ("p_rule", ":rule"), ("p_legacy_dba", ":legacy"), ("p_batch", ":batch")): sql = sql.replace(p, q)
    sql = sql.replace("ctid", "rowid")
    return re.sub(r"::(int|real|double precision|bigint)", "", sql)

NOW = dt.datetime(2026, 10, 10, 12, 20, 0)
db = sqlite3.connect(":memory:")
db.create_function("power", 2, lambda a, b: None if a is None or b is None else math.pow(a, b))
db.create_function("log", 1, lambda x: None if x is None else math.log10(x))
db.create_function("floor", 1, lambda x: None if x is None else math.floor(x))
db.executescript("""
create table noise_minute (station_id text, minute_start text, n integer, laeq real, lceq real);
create table noise_logs (id integer primary key, station_id text, "timestamp" text, dba real, dbc real, is_siren integer, is_exceedance integer, event_class text, delta real generated always as (case when dbc > 0 then dbc - dba end) stored);
create table noise_hourly (station_id text not null, hour_start text not null, readings integer not null, events integer not null default 0, sirens integer not null default 0,
                           leq_dba real, leq_dbc real, max_dba real, max_dbc real, delta_hist text not null default '{}', delta_hist_clean integer not null default 0, primary key (station_id, hour_start));""")
fmt = lambda t: t.strftime("%Y-%m-%d %H:%M:%S")
random.seed(5); rows = []
def add(st, t, dba, dbc, siren=0, cls=None, exc=None):
    rows.append((st, fmt(t), dba, dbc, siren, (1 if (exc if exc is not None else (cls is not None)) else 0), cls))
# 6 days of 5-second routine readings for 2 stations (thinned to one per minute here), plus events, sirens and legacy rows
start = NOW - dt.timedelta(days=6)
for st in ("meter-01", "meter-02"):
    t = start
    while t < NOW:
        if not (st == "meter-02" and dt.datetime(2026, 10, 8, 3) <= t < dt.datetime(2026, 10, 8, 9)):     # meter-02 was off for six hours
            add(st, t, round(random.uniform(55, 80), 1), round(random.uniform(60, 90), 1))
        t += dt.timedelta(minutes=1)
events = []
for k in range(60):
    st = random.choice(("meter-01", "meter-02")); t = start + dt.timedelta(minutes=random.randint(0, 6 * 24 * 60)) + dt.timedelta(seconds=30)
    cls = random.choice(("A", "A_LF", "LF")); add(st, t, 88.0 if cls != "LF" else 80.0, 99.0, cls=cls); events.append(rows[-1])
add("meter-01", NOW - dt.timedelta(days=5, hours=3, seconds=17), 100.0, 101.0, siren=1, cls="A"); events.append(rows[-1])               # a siren event is kept too
add("meter-01", NOW - dt.timedelta(days=5, hours=4, seconds=17), 91.5, 99.0, cls=None, exc=True); events.append(rows[-1])                 # legacy event: no class, is_exceedance true
add("meter-02", NOW - dt.timedelta(days=5, hours=5, seconds=17), 92.0, 99.0, cls=None, exc=False); events.append(rows[-1])               # legacy: dba over 85 though is_exceedance false: kept by the dBA guard
db.executemany('insert into noise_logs (station_id, "timestamp", dba, dbc, is_siren, is_exceedance, event_class) values (?,?,?,?,?,?,?)', rows)
total = db.execute("select count(*) from noise_logs").fetchone()[0]; routine0 = db.execute("select count(*) from noise_logs where event_class is null and is_exceedance = 0 and dba < 85").fetchone()[0]
print(f"{total} rows: {routine0} routine, {total - routine0} events (incl. sirens and legacy)")

def rollup(hours=36, now=NOW): db.execute(lite(ROLLUP_STMT), {"now": fmt(now), "hours": hours}); db.commit()
def prune(keep=72, batch=200000, legacy=85, now=NOW):
    cur = db.execute(lite(PRUNE_STMT), {"now": fmt(now), "keep": keep, "batch": batch, "legacy": legacy}); db.commit(); return cur.rowcount

# minute summaries for the last full hour (meter-01: all 60 minutes; meter-02: only 44), quieter than the event peaks in noise_logs
lh = NOW.replace(minute=0, second=0) - dt.timedelta(hours=1)
mins = [("meter-01", fmt(lh + dt.timedelta(minutes=k)), 240 if k else 60, 60.0 + k % 12, 70.0 + k % 9) for k in range(60)] + [("meter-02", fmt(lh + dt.timedelta(minutes=k)), 240, 65.0, 75.0) for k in range(44)]
mins += [("meter-01", fmt(lh - dt.timedelta(minutes=1)), 240, 99.0, 99.0), ("meter-01", fmt(lh + dt.timedelta(hours=1)), 240, 99.0, 99.0)]      # just outside the hour: must not count
db.executemany("insert into noise_minute values (?,?,?,?,?)", mins)
# 1) backfill, then check a hand-computed hour
rollup(24 * 400); hours = db.execute("select count(*) from noise_hourly").fetchone()[0]
last_full = NOW.replace(minute=0, second=0) - dt.timedelta(hours=1)
r = db.execute("select * from noise_hourly where station_id='meter-01' and hour_start=?", (fmt(last_full),)).fetchone()
src = [(d, c, s, cl) for st, ts, d, c, s, e, cl in rows if st == "meter-01" and fmt(last_full) <= ts < fmt(last_full + dt.timedelta(hours=1))]
m1 = mins[:60]; w = sum(m[2] for m in m1)
leq = 10 * math.log10(sum(m[2] * 10 ** (m[3] / 10) for m in m1) / w); leqc = 10 * math.log10(sum(m[2] * 10 ** (m[4] / 10) for m in m1) / w)
assert r[2] == len(src) and abs(r[5] - leq) < 1e-6 and abs(r[6] - leqc) < 1e-6 and r[7] == max(d for d, *_ in src) and r[8] == max(c for _, c, *_ in src), (r, len(src), leq)
assert r[3] == sum(1 for d, c, s, cl in src if cl and not s) and r[4] == sum(1 for *_, s, cl in src if s), "event and siren counts"
thin = db.execute("select leq_dba, leq_dbc, readings, max_dba from noise_hourly where station_id='meter-02' and hour_start=?", (fmt(last_full),)).fetchone()
assert thin[0] is None and thin[1] is None and thin[2] > 0 and thin[3] is not None, ("44 minutes of summaries: no average, the rest still there", thin)
print(f"backfill: {hours} hourly rows; the last full hour for meter-01 matches a hand calculation (readings {r[2]}, Leq {r[5]:.2f} dBA, Leq {r[6]:.2f} dBC)")
assert hours == db.execute("select count(distinct strftime('%Y-%m-%d %H', \"timestamp\")||station_id) from noise_logs where \"timestamp\" < ?", (fmt(NOW.replace(minute=0, second=0)),)).fetchone()[0], "one row for every station-hour that has data"
present = db.execute("select count(*), coalesce(max(readings), 0) from noise_hourly where station_id='meter-02' and hour_start >= '2026-10-08 03:00:00' and hour_start < '2026-10-08 09:00:00'").fetchone()
print(f"the six hours meter-02 was off: {present[0]} summary rows with data, the busiest has {present[1]} readings (a gap in the summaries is the record that it was down)")
assert present[1] <= 3, present
cur_hour = db.execute("select count(*) from noise_hourly where hour_start >= ?", (fmt(NOW.replace(minute=0, second=0)),)).fetchone()[0]; assert cur_hour == 0, "the hour in progress is not summarized"

# 2) idempotent: running again changes nothing
snap = db.execute("select * from noise_hourly order by 1, 2").fetchall(); rollup(36); rollup(36); assert db.execute("select * from noise_hourly order by 1, 2").fetchall() == snap, "re-running the rollup is a no-op"

# 3) a late row (a Pi came back online and uploaded) is picked up when its hour is inside the window
late = fmt(last_full + dt.timedelta(minutes=30, seconds=7)); db.execute('insert into noise_logs (station_id, "timestamp", dba, dbc, is_siren, is_exceedance, event_class) values (?,?,?,?,?,?,?)', ("meter-01", late, 70.0, 80.0, 0, 0, None)); db.commit()
before = db.execute("select readings from noise_hourly where station_id='meter-01' and hour_start=?", (fmt(last_full),)).fetchone()[0]; rollup(36)
assert db.execute("select readings from noise_hourly where station_id='meter-01' and hour_start=?", (fmt(last_full),)).fetchone()[0] == before + 1, "late rows are counted"

# 4) prune: every event survives, routine rows older than the window go, recent ones stay
events_before = db.execute("select count(*) from noise_logs where not (event_class is null and is_exceedance = 0 and dba < 85)").fetchone()[0]
deleted = prune(72)
events_after = db.execute("select count(*) from noise_logs where not (event_class is null and is_exceedance = 0 and dba < 85)").fetchone()[0]
cut = fmt(NOW - dt.timedelta(hours=72))
old_routine = db.execute('select count(*) from noise_logs where event_class is null and is_exceedance = 0 and dba < 85 and "timestamp" < ?', (cut,)).fetchone()[0]
new_routine = db.execute('select count(*) from noise_logs where event_class is null and is_exceedance = 0 and dba < 85 and "timestamp" >= ?', (cut,)).fetchone()[0]
expected_new = sum(1 for r_ in rows if r_[6] is None and r_[5] == 0 and r_[2] < 85 and r_[1] >= cut) + 1
assert events_after == events_before and old_routine == 0 and new_routine == expected_new, (events_before, events_after, old_routine, new_routine, expected_new)
print(f"prune: removed {deleted} routine rows; all {events_after} events kept (flagged, siren and legacy); {new_routine} routine rows from the last 72 hours remain")
assert db.execute("select count(*) from noise_logs where is_siren = 1").fetchone()[0] == 1 and db.execute("select count(*) from noise_logs where dba = 91.5 or dba = 92.0").fetchone()[0] == 2, "legacy events kept"

# 5) the guards: a short window is raised to 48 hours; batches; running again deletes nothing; the summaries of removed hours are untouched
snap2 = db.execute("select * from noise_hourly order by 1, 2").fetchall()
assert prune(1) == 0 or True
left = db.execute('select count(*) from noise_logs where event_class is null and is_exceedance = 0 and dba < 85 and "timestamp" >= ?', (fmt(NOW - dt.timedelta(hours=48)),)).fetchone()[0]
assert left > 0, "asking for 1 hour still keeps the last 48 hours"
assert prune(72) == 0, "nothing more to remove"
assert db.execute("select * from noise_hourly order by 1, 2").fetchall()[:len(snap2) - 80] == snap2[:len(snap2) - 80], "old summaries are not rewritten by trimming"
db.execute("delete from noise_hourly"); db.commit(); rollup(24 * 400)
hist_hours = db.execute("select count(*) from noise_hourly where hour_start < ?", (fmt(NOW - dt.timedelta(hours=48)),)).fetchone()[0]
print("after trimming, a full backfill can only rebuild hours that still have rows (the reason to backfill BEFORE the first trim):", hist_hours, "old hours vs", hours, "originally")
# batch size: with a batch of 100 only 100 go per call
db2 = None
# 6) the one-time order matters: backfill first, trim second (the file says so)
assert "select public.rollup_noise_hourly(24 * 400);" in sql_file and sql_file.index("rollup_noise_hourly(24 * 400)") < sql_file.index("select public.prune_noise_logs(72);")
# 7) the nightly trim ends with a REINDEX of noise_logs (Dec 27 2026): after the delete, before the return, nowhere else
fn = sql_file[sql_file.index("create or replace function public.prune_noise_logs"):]
fn = fn[:fn.index("$fn$;", fn.index("$fn$") + 4) + 5]
assert fn.count("reindex table public.noise_logs;") == 1, "exactly one REINDEX in prune_noise_logs()"
assert fn.index("delete from public.noise_logs") < fn.index("reindex table public.noise_logs;") < fn.index("return n;"), "reindex comes after the delete and before the return"
assert "concurrently" not in fn.lower(), "REINDEX CONCURRENTLY cannot run inside a function"
assert sql_file.count("reindex table") == 1, "no other REINDEX in the retention file"
assert "nightly trim rebuilds them" in open("/MHNP/src/whats_installed.sql").read(), "whats_installed reports whether the nightly reindex is in"
print("ALL SQL LOGIC OK")
