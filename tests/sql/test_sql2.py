import sqlite3, math, random, re, datetime as dt, json
exec(open("/MHNP/tests/sql/stmts2.py").read())
sql_file = open("/MHNP/src/noise_logs_retention.sql").read()
for name, st in (("rollup", ROLLUP_STMT), ("baseline (summaries)", BASELINE_HYBRID), ("baseline (raw readings)", BASELINE_LEGACY), ("prune", PRUNE_STMT), ("backfill", BACKFILL_STMT)):
    assert st in sql_file, f"the tested {name} statement is the one in the file"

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
    sql = sql.replace("jsonb_object_agg(t.k, t.v)", "json_group_object(t.k, t.v)")
    sql = sql.replace("(e.key)::int", "cast(e.key as integer)").replace("(e.value)::bigint", "cast(e.value as integer)").replace("'{}'::jsonb", "'{}'")
    sql = re.sub(r"\bleast\(", "min(", sql); sql = re.sub(r"\bgreatest\(", "max(", sql)
    for p, q in (("p_station", ":station"), ("p_min_dba", ":pmin"), ("p_max_dba", ":pmax"), ("p_rule", ":rule"), ("p_legacy_dba", ":legacy"), ("p_batch", ":batch")): sql = sql.replace(p, q)
    sql = sql.replace("ctid", "rowid")
    return re.sub(r"::(int|real|double precision|bigint)", "", sql)

NOW = dt.datetime(2026, 10, 14, 12, 20, 0); fmt = lambda t: t.strftime("%Y-%m-%d %H:%M:%S")
db = sqlite3.connect(":memory:")
db.create_function("power", 2, lambda a, b: None if a is None or b is None else math.pow(a, b))
db.create_function("log", 1, lambda x: None if x is None else math.log10(x))
db.create_function("floor", 1, lambda x: None if x is None else math.floor(x))
db.executescript("""
create table noise_minute (station_id text, minute_start text, n integer, laeq real, lceq real);
create table noise_logs (id integer primary key, station_id text, "timestamp" text, dba real, dbc real, delta real, is_siren integer, is_exceedance integer, event_class text);
create table noise_hourly (station_id text not null, hour_start text not null, readings integer not null, events integer not null default 0, sirens integer not null default 0,
  leq_dba real, leq_dbc real, max_dba real, max_dbc real, delta_hist text not null default '{}', delta_hist_clean integer not null default 0, primary key (station_id, hour_start));""")
random.seed(21); rows = []
def add(st, t, dba, dbc, siren=0, cls=None):
    delta = round(dbc - dba, 3) if dbc and dbc > 0 else None
    rows.append((st, fmt(t), dba, dbc, delta, siren, 1 if cls else 0, cls))
# 14.5 days of readings (one a minute is enough here) for two stations with different delta personalities; meter-02 is off for six hours
for st, mu, sd in (("meter-01", 8.0, 4.0), ("meter-02", 13.0, 6.0)):
    t = NOW - dt.timedelta(days=14, hours=12)
    while t < NOW:
        if not (st == "meter-02" and dt.datetime(2026, 10, 12, 3) <= t < dt.datetime(2026, 10, 12, 9)):
            dba = round(random.uniform(48, 84.9), 1); delta = random.gauss(mu, sd) + (3 if 6 <= t.hour <= 22 else -2)
            add(st, t, dba, round(dba + delta, 1))
        t += dt.timedelta(minutes=1)
for k in range(80):
    st = random.choice(("meter-01", "meter-02")); t = NOW - dt.timedelta(minutes=random.randint(30, 14 * 24 * 60)); cls = random.choice(("A", "A_LF", "LF"))
    add(st, t, 88.0 if cls != "LF" else 80.0, 99.0, cls=cls)
# edge cases the histogram must treat correctly: a siren, a reading with no dBC, a reading at exactly 85 dBA, very large and very negative deltas
t0 = NOW - dt.timedelta(days=3, hours=1, minutes=5)
add("meter-01", t0, 70.0, 80.0, siren=1, cls="A"); add("meter-01", t0 + dt.timedelta(seconds=10), 70.0, 0.0); add("meter-01", t0 + dt.timedelta(seconds=20), 85.0, 95.0)
add("meter-01", t0 + dt.timedelta(seconds=30), 60.0, 100.0); add("meter-01", t0 + dt.timedelta(seconds=40), 70.0, 61.0)
# a flagged intense rumble in the same hour: 80 dBA is inside the 55 to 85 band, but it is an event, not everyday sound (Nov 15 2026)
add("meter-01", t0 + dt.timedelta(seconds=50), 80.0, 99.0, cls="LF")
db.executemany('insert into noise_logs (station_id, "timestamp", dba, dbc, delta, is_siren, is_exceedance, event_class) values (?,?,?,?,?,?,?,?)', rows); db.commit()
print(f"{len(rows)} rows for two stations")

def rollup(hours=36, now=NOW): db.execute(lite(ROLLUP_STMT), {"now": fmt(now), "hours": hours}); db.commit()
def prune(keep=72, now=NOW): c = db.execute(lite(PRUNE_STMT), {"now": fmt(now), "keep": keep, "batch": 10**9, "legacy": 85}); db.commit(); return c.rowcount
def baseline(station, days=14, rule=10.0, now=NOW):
    return db.execute(lite(BASELINE_HYBRID), {"now": fmt(now), "station": station, "days": days, "pmin": 55, "pmax": 85, "rule": rule}).fetchone()
def exact(station, days=14, rule=10.0, now=NOW, since_hour=False):
    lo = fmt(now - dt.timedelta(days=days)); vals = sorted(r[4] for r in rows if r[0] == station and r[6] == 0 and r[4] is not None and 55 <= r[2] < 85 and r[1] >= lo)
    def pc(p): k = (len(vals) - 1) * p; f = math.floor(k); c = math.ceil(k); return vals[f] + (vals[c] - vals[f]) * (k - f)
    return len(vals), pc(0.5), pc(0.9), sum(1 for v in vals if v > rule) / len(vals)

# 1) the histogram stored for an hour matches a hand count, including clipping and exclusions
rollup(24 * 400)
hour = t0.replace(minute=0, second=0); key = fmt(hour)
mine = [r for r in rows if r[0] == "meter-01" and key <= r[1] < fmt(hour + dt.timedelta(hours=1)) and r[6] == 0 and r[4] is not None and 55 <= r[2] < 85]
want = {}
for r in mine: b = int(min(30, max(-5, math.floor(r[4])))); want[str(b)] = want.get(str(b), 0) + 1
got = json.loads(db.execute("select delta_hist from noise_hourly where station_id='meter-01' and hour_start=?", (key,)).fetchone()[0])
assert got == want, (got, want)
assert "30" in got and "-5" in got, "the extreme deltas are clipped into the end bins"
assert "19" not in got, "the flagged rumble (80 dBA, +19 dB) is not in the everyday histogram: " + str(got)
assert sum(got.values()) == len(mine), "no siren, no reading without dBC, nothing at 85 dBA or over"
print(f"histogram for one hour matches a hand count ({len(mine)} readings in {len(got)} bins, extremes clipped to -5 and 30)")
cols = db.execute("select readings, events, sirens, leq_dba from noise_hourly where station_id='meter-01' and hour_start=?", (key,)).fetchone(); assert cols[2] == 1 and cols[0] >= 5
assert db.execute("select min(delta_hist_clean) from noise_hourly").fetchone()[0] == 1, "every hour the new rollup writes is marked clean"

# 1b) the one-time repair for hours summarized the old way (events counted): subtract the events once, mark the hour, change nothing the second time
dirty = dict(want); dirty["19"] = dirty.get("19", 0) + 1                      # what the old rollup stored for this hour: the LF event (+19 dB) was counted
db.execute("update noise_hourly set delta_hist = ?, delta_hist_clean = 0 where station_id='meter-01' and hour_start=?", (json.dumps(dirty), key)); db.commit()
tc = db.total_changes; db.execute(lite(BACKFILL_STMT)); db.commit(); changed = db.total_changes - tc   # (a statement that starts with WITH has no rowcount in sqlite3)
got2 = json.loads(db.execute("select delta_hist, delta_hist_clean from noise_hourly where station_id='meter-01' and hour_start=?", (key,)).fetchone()[0])
assert got2 == want, ("the repair takes the event back out", got2, want)
assert changed >= 1 and db.execute("select min(delta_hist_clean) from noise_hourly").fetchone()[0] == 1, "and every hour is marked clean afterwards"
snap = db.execute("select station_id, hour_start, delta_hist from noise_hourly order by 1, 2").fetchall()
tc = db.total_changes; db.execute(lite(BACKFILL_STMT)); db.commit()
assert db.total_changes == tc and db.execute("select station_id, hour_start, delta_hist from noise_hourly order by 1, 2").fetchall() == snap, "running the repair again changes nothing"
print("the one-time repair removes the flagged events from old summaries, once")
assert all(json.loads(h) == {} for (h,) in db.execute("select delta_hist from noise_hourly where readings = 0")), "empty hours have empty histograms"

# 2) the baseline from summaries matches the exact figures, before trimming
tol = {"median": 0.5, "p90": 0.5, "share": 0.02}
for st in ("meter-01", "meter-02"):
    n, med, p90, share = baseline(st); en, emed, ep90, eshare = exact(st)
    assert abs(n - en) <= 0.01 * en, (n, en)
    assert abs(med - emed) <= tol["median"] and abs(p90 - ep90) <= tol["p90"] and abs(share - eshare) <= tol["share"], (st, (n, med, p90, share), (en, emed, ep90, eshare))
    print(f"{st}: before trimming  summaries n={n} median {med:.2f} p90 {p90:.2f} share {share:.3f}  |  exact n={en} median {emed:.2f} p90 {ep90:.2f} share {eshare:.3f}")

# 3) THE POINT: trim the routine readings, and the 14-day baseline does not move
before = {st: baseline(st) for st in ("meter-01", "meter-02")}
deleted = prune(72)
remaining_routine = db.execute("select count(*) from noise_logs where event_class is null and is_exceedance = 0").fetchone()[0]
print(f"trimmed {deleted} routine rows; {remaining_routine} remain (the last 72 hours)")
for st in ("meter-01", "meter-02"):
    after = baseline(st); en, emed, ep90, eshare = exact(st)
    assert after == before[st], (after, before[st])
    assert abs(after[1] - emed) <= 0.5 and abs(after[2] - ep90) <= 0.5 and abs(after[3] - eshare) <= 0.02
    # what the OLD function would now say, from the 3 days still in the table
    n3, m3, p3, s3 = exact(st, days=3)
    print(f"{st}: after trimming   summaries n={after[0]} median {after[1]:.2f} p90 {after[2]:.2f}  (unchanged)  | the old method on the 3 days left: n={n3} median {m3:.2f} p90 {p3:.2f}")

# 4) different windows, a different rule, and the hour in progress
for days in (1, 3, 7, 14):
    n, med, p90, share = baseline("meter-01", days=days); en, emed, ep90, eshare = exact("meter-01", days=days)
    assert abs(n - en) <= max(60, 0.02 * en) and abs(med - emed) <= 0.6 and abs(p90 - ep90) <= 0.6, (days, (n, med, p90), (en, emed, ep90))
for rule in (5.0, 10.0, 12.5, 20.0):
    n, med, p90, share = baseline("meter-02", rule=rule); en, emed, ep90, eshare = exact("meter-02", rule=rule)
    assert abs(share - eshare) <= 0.02, (rule, share, eshare)
print("windows of 1, 3, 7 and 14 days and rules of 5, 10, 12.5 and 20 dB all agree with the exact figures")
fresh = NOW.replace(minute=0, second=0) + dt.timedelta(seconds=15)
for k in range(30): add("meter-01", fresh + dt.timedelta(seconds=k * 5), 70.0, 95.0)                 # 30 new readings, each delta +25, in the hour in progress
db.executemany('insert into noise_logs (station_id, "timestamp", dba, dbc, delta, is_siren, is_exceedance, event_class) values (?,?,?,?,?,?,?,?)', rows[-30:]); db.commit()
n_new = baseline("meter-01")[0]
assert n_new == before["meter-01"][0] + 30, (n_new, before["meter-01"][0])
add("meter-01", fresh + dt.timedelta(seconds=200), 80.0, 99.0, cls="LF")                              # a flagged rumble in the hour in progress is not everyday sound either
db.executemany('insert into noise_logs (station_id, "timestamp", dba, dbc, delta, is_siren, is_exceedance, event_class) values (?,?,?,?,?,?,?,?)', rows[-1:]); db.commit()
assert baseline("meter-01")[0] == n_new, "a flagged event in the hour in progress is not counted as everyday sound"

print("readings in the hour in progress are counted from the raw rows (+30)")
# an hour later that hour has been summarized: the 30 readings are now counted from its histogram, once, and the window has slid forward an hour
later = NOW + dt.timedelta(hours=1); rollup(36, now=later)
n_rolled = baseline("meter-01", now=later); e_n, e_med, e_p90, e_share = exact("meter-01", now=later)
assert abs(n_rolled[0] - e_n) <= 0.01 * e_n and abs(n_rolled[1] - e_med) <= 0.5 and abs(n_rolled[2] - e_p90) <= 0.5, (n_rolled, (e_n, e_med, e_p90))
print(f"an hour later (hour summarized, window slid on): summaries n={n_rolled[0]} vs exact n={e_n}, median {n_rolled[1]:.2f} vs {e_med:.2f}; nothing counted twice")

# 5) no data at all, and one station with no readings in the band
assert baseline("meter-99")[0] == 0 and baseline("meter-99")[1] is None and baseline("meter-99")[3] is None, "an unknown station returns zero readings and no numbers (the site then hides the line)"

# 6) the site's rule: a station needs 720 readings before the line is drawn (an hour of 5 s readings)
assert baseline("meter-01")[0] >= 720
print("ALL BASELINE LOGIC OK")
