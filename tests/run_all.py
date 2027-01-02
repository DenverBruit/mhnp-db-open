#!/usr/bin/env python3
"""Run every Mile High Noise Project test with one command.

    python tests/run_all.py                 # everything that can run here
    python tests/run_all.py pi sql          # only some suites
    python tests/run_all.py --list          # what exists, and its status

It needs a checkout of the meter code, mhnp-pi, next to this repo (or say where with an env var):
    ../mhnp-pi                    or MHNP_PI=/path/to/mhnp-pi

How the paths work: the tests were written in chat sandboxes, so every file they use is written as
/MHNP/... in the test source:
    /MHNP/src/<file>    the current Pi code and sql/*.sql (from the two repos)
    /MHNP/tests/...     this tests/ folder
    /MHNP/tmp/...       scratch space (screenshots, copies)
The runner copies tests/ into a fresh work folder (.work/ in this repo, not committed), replaces /MHNP with
that folder's real path, links the source files in, and runs each test from its own folder.

Results: PASS, FAIL, and for tests already known to be out of date STALE (expected to fail; doesn't fail the run)
or FIXED (a stale test now passes: take it off the stale list). SKIP means a test needs something not here
(a real Postgres, or a SQL file that was never saved). The run fails only on FAIL.
"""
import os, re, sys, shutil, subprocess, time, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
TESTS = ROOT / "tests"
PI = pathlib.Path(os.environ.get("MHNP_PI", ROOT.parent / "mhnp-pi")).resolve()
WORK = pathlib.Path(os.environ.get("MHNP_WORK", ROOT / ".work")).resolve()

PY, NODE = "py", "node"
# (suite, file, how, status, note). status: ok | stale | skip
# stale = known out of date (written against older code); skip = can't run without something missing here.
TESTS_LIST = [
    ("research", "research/test_federal_bass_gap.py", PY, "ok", ""),
    ("research", "research/test_tires_vs_engine.py", PY, "ok", ""),
    ("pi", "pi/test_capture_main.py", PY, "ok", ""),
    ("pi", "pi/test_episode.py", PY, "ok", ""),
    ("pi", "pi/test_episode_loop.py", PY, "ok", ""),
    ("pi", "pi/test_local_feed.py", PY, "ok", ""),
    ("pi", "pi/test_init_detector.py", PY, "ok", ""),
    ("pi", "pi/test_clock_guard.py", PY, "ok", ""),
    ("pi", "pi/test_distance.py", PY, "ok", ""),
    ("pi", "pi/test_cadence.py", PY, "ok", ""),
    ("pi", "pi/test_fakedb.py", PY, "ok", ""),
    ("pi", "pi/test_audio_samples_sql.py", PY, "ok", ""),
    ("pi", "pi/smoke2.py", PY, "ok", ""),
    ("pi", "pi/integ.py", PY, "ok", ""),
    ("pi", "pi/test_filer.py", PY, "ok", ""),
    ("pi", "pi/test_file311_off.py", PY, "ok", ""),
    ("pi", "pi/test_wifi.py", PY, "ok", ""),
    ("pi", "pi/test_requirements_by_role.py", PY, "ok", ""),
    ("pi", "pi/test_sensor_power_default.py", PY, "ok", ""),
    ("pi", "pi/test_dbz.py", PY, "ok", ""),
    ("pi", "pi/test_sensor_settle.py", PY, "ok", ""),
    ("pi", "pi/test_sensor_status.py", PY, "ok", ""),
    ("pi", "pi/test_oct_bands.py", PY, "ok", ""),
    ("pi", "pi/test_oct_series.py", PY, "ok", ""),
    ("pi", "pi/test_oct_pulse.py", PY, "ok", ""),
    ("pi", "pi/test_pass_sound_capture.py", PY, "ok", ""),
    ("pi", "pi/test_pass_night_floor.py", PY, "ok", ""),
    ("pi", "pi/test_bench_power_cycle.py", PY, "ok", ""),
    ("classifier", "classifier/test_peak.py", PY, "ok", ""),
    ("classifier", "classifier/test_siren.py", PY, "ok", ""),
    ("classifier", "classifier/test_siren_base.py", PY, "ok", ""),
    ("classifier", "classifier/test_siren_tone.py", PY, "ok", ""),
    ("classifier", "classifier/test_corridor.py", PY, "ok", ""),
    ("classifier", "classifier/test_groups.py", PY, "ok", ""),
    ("classifier", "classifier/test_capture.py", PY, "ok", ""),
    ("device_auth", "device_auth/test_backoff.py", PY, "ok", ""),
    ("device_auth", "device_auth/test_main.py", PY, "skip", "needs a local Postgres + PostgREST (see device_auth/README.md)"),
    ("device_auth", "device_auth/test_resync.py", PY, "skip", "needs a local Postgres + PostgREST (see device_auth/README.md)"),
    ("m311", "m311/run_mock.py", PY, "ok", ""),
    ("m311", "m311/run_recv.py", PY, "ok", ""),
    ("m311", "m311/test_submit_safety.py", PY, "ok", ""),
    ("sql", "sql/test_sql2.py", PY, "ok", ""),
    ("sql", "sql/test_sql_all.py", PY, "ok", ""),
    ("sql", "sql/test_meter_test_times.py", PY, "ok", ""),
    ("sql", "sql/test_hourly_leq_from_minutes_pg.py", PY, "skip", "needs a throwaway Postgres (set PG_TEST_URL): run by hand, it runs noise_logs_retention.sql on it"),
    ("sql", "sql/test_burst_cache.py", PY, "ok", ""),
    ("sql", "sql/test_noise_daily_year.py", PY, "ok", ""),
    ("sql", "sql/test_monthly_night70.py", PY, "ok", ""),
    ("sql", "sql/test_admin_health_pg.mjs", NODE, "skip", "needs PGlite (npm i @electric-sql/pglite; set PGLITE to its folder): run by hand, it runs the new SQL against a real Postgres"),
    ("sql", "sql/test_oct_bands_sql.py", PY, "ok", ""),
    ("sql", "sql/test_oct_band_view_sql.py", PY, "ok", ""),
    ("sql", "sql/test_oct_band_series_sql.py", PY, "ok", ""),
    ("sql", "sql/test_pass_sound_score_sql.py", PY, "ok", ""),
    ("sql", "sql/test_oct_band_shapes_sql.py", PY, "ok", ""),
    ("sql", "sql/test_pass_pulse_sql.py", PY, "ok", ""),
    ("sql", "sql/test_pass_pulse_peak_sql.py", PY, "ok", ""),
    ("sql", "sql/test_devices_sensor_model_sql.py", PY, "ok", ""),
    ("sql", "sql/test_device_history_sql.py", PY, "ok", ""),
    ("sql", "sql/test_heard_rain_restart.py", PY, "ok", ""),
    ("sql", "sql/test_oct_band_series_pg.mjs", NODE, "skip", "needs PGlite (npm i @electric-sql/pglite; set PGLITE to its folder): run by hand, it runs oct_bands.sql then oct_band_series.sql against a real Postgres"),
    ("sql", "sql/test_oct_band_shapes_pg.mjs", NODE, "skip", "needs PGlite (npm i @electric-sql/pglite; set PGLITE to its folder): run by hand, it runs oct_band_shapes.sql against a real Postgres"),
    ("sql", "sql/test_oct_bands_pg.mjs", NODE, "skip", "needs PGlite (npm i @electric-sql/pglite; set PGLITE to its folder): run by hand, it runs oct_bands.sql against a real Postgres"),
    ("sql", "sql/test_pass_pulse_pg.mjs", NODE, "skip", "needs PGlite (npm i @electric-sql/pglite; set PGLITE to its folder): run by hand, it runs oct_bands.sql, oct_band_series.sql then pass_pulse.sql against a real Postgres"),
    ("sql", "sql/test_pass_pulse_peak_pg.mjs", NODE, "skip", "needs PGlite (npm i @electric-sql/pglite; set PGLITE to its folder): run by hand, it runs the earlier Oct files, pass_pulse.sql then pass_pulse_peak.sql against a real Postgres"),
    ("sql", "sql/alerts/test_alerts.py", PY, "ok", ""),
    ("sql", "sql/contact_alert/test_contact_alert.py", PY, "ok", ""),
    ("sql", "sql/relabel/test_relabel.py", PY, "ok", ""),
    ("sql", "sql/test_filer_alerts.py", PY, "ok", ""),
    ("sql", "sql/test_backup_alerts.py", PY, "ok", ""),
    ("sql", "sql/test_scheduled_jobs.py", PY, "ok", ""),
    ("sql", "sql/test_backup_logins.py", PY, "ok", ""),
    ("sql", "sql/test_reindex_noise_logs.py", PY, "ok", ""),
    ("sql", "sql/test_research_set_asides.py", PY, "ok", ""),
    ("sql", "sql/test_label_privacy.py", PY, "ok", ""),
]
TIMEOUT = {}
# Not tests: generators that once wrote the stmts*.py files from SQL (kept for history), and helpers.
NOT_TESTS = {"sql/make_sql2.py", "sql/alerts/make_alerts.py", "sql/contact_alert/make_contact_alert.py",
             "sql/host_wanted/make_host_sql.py", "sql/relabel/make_relabel.py", "classifier/lvl.py", "run_all.py"}

STUB_SMBUS = '''class SMBus:
    def __init__(self, n=1): pass
    def read_byte_data(self, a, r): return 0xA0
    def write_byte_data(self, a, r, v): pass
    def read_i2c_block_data(self, a, r, n): return [70, 0, 85, 0][:n]
    def read_byte(self, a): return 0
    def close(self): pass
'''
STUB_SOCKETIO = '''class SocketIO:
    def __init__(self, *a, **k): pass
    def emit(self, *a, **k): pass
    def run(self, *a, **k): pass
'''


def need(path, what):
    if not path.exists():
        sys.exit(f"Can't find {what} at {path}. Clone it there, or set the env var (see the top of run_all.py).")


def link_flat(src_dir, dest, skip=(".git", ".github", "node_modules")):
    for p in src_dir.iterdir():
        if p.name in skip or p.name.startswith(".git"):
            continue
        t = dest / p.name
        if not t.exists():
            t.symlink_to(p, target_is_directory=p.is_dir())


def build():
    need(PI / "main.py", "the mhnp-pi checkout")
    if WORK.exists():
        shutil.rmtree(WORK)
    w = str(WORK)
    # tests/ with /MHNP replaced by the work folder
    for p in TESTS.rglob("*"):
        rel = p.relative_to(TESTS)
        if "__pycache__" in rel.parts:
            continue
        t = WORK / "tests" / rel
        if p.is_dir():
            t.mkdir(parents=True, exist_ok=True); continue
        t.parent.mkdir(parents=True, exist_ok=True)
        try:
            t.write_text(p.read_text(encoding="utf-8").replace("/MHNP", w), encoding="utf-8")
        except UnicodeDecodeError:
            shutil.copy2(p, t)
    # src/: Pi code and SQL, side by side as the chat sandboxes had them
    src = WORK / "src"; src.mkdir(parents=True)
    link_flat(PI, src); link_flat(ROOT / "sql", src); link_flat(ROOT / "research", src)
    # scratch the old sandboxes prepared by hand
    tmp = WORK / "tmp"
    for d in set(re.findall(r"/MHNP/tmp/([A-Za-z0-9_]+)/", "\n".join(
            p.read_text(encoding="utf-8", errors="ignore") for p in TESTS.rglob("*") if p.is_file()))):
        (tmp / d).mkdir(parents=True, exist_ok=True)
    (tmp / "s").mkdir(exist_ok=True); (tmp / "s" / "yamnet.tflite").write_bytes(b"")   # the model is faked in the tests
    t2 = tmp / "t2"; t2.mkdir(exist_ok=True)                                          # folder the Pi tests run main.py from
    link_flat(PI, t2)
    shutil.copy2(WORK / "tests" / "pi" / "test_capture_main.py", t2 / "test_capture_main.py")
    da = tmp / "da" / "stubs"; da.mkdir(parents=True)                               # device_auth's $S
    (da / "smbus2.py").write_text(STUB_SMBUS); (da / "flask_socketio.py").write_text(STUB_SOCKETIO)


def missing_sources(rel):
    text = (WORK / "tests" / rel).read_text(encoding="utf-8", errors="ignore")
    out = []
    for name in sorted(set(re.findall(re.escape(str(WORK / "src")) + r"/([A-Za-z0-9_./-]+\.(?:json|sql|py|html|js))(?![A-Za-z])", text))):
        if not (WORK / "src" / name).exists():
            out.append(name)
    return out


def run_one(rel, how):
    path = WORK / "tests" / rel
    env = dict(os.environ)
    env["PYTHONPATH"] = os.pathsep.join([str(WORK / "src"), str(path.parent), env.get("PYTHONPATH", "")]).rstrip(os.pathsep)
    env["S"] = str(WORK / "tmp" / "da")
    env.setdefault("MPLBACKEND", "Agg")
    cmd = [sys.executable, str(path)] if how == PY else ["node", str(path)]
    t0 = time.time()
    try:
        r = subprocess.run(cmd, cwd=path.parent, env=env, capture_output=True, text=True, timeout=TIMEOUT.get(rel, 600))
        out, code = (r.stdout + r.stderr), r.returncode
    except subprocess.TimeoutExpired as e:
        out, code = f"timed out after {e.timeout} s", -1
    ok = code == 0
    return ok, out, time.time() - t0


def main(argv):
    if "--list" in argv:
        for s, f, how, st, note in TESTS_LIST:
            print(f"{s:12} {f:42} {st:6} {note}")
        return 0
    suites = [a for a in argv if not a.startswith("-")]
    unknown = sorted(set(suites) - {t[0] for t in TESTS_LIST})
    if unknown:
        sys.exit(f"Unknown suite(s): {', '.join(unknown)}. Suites: {', '.join(sorted({t[0] for t in TESTS_LIST}))}")
    listed = {t[1] for t in TESTS_LIST}
    strays = sorted(str(p.relative_to(TESTS)) for p in TESTS.rglob("*") if p.suffix in (".py", ".mjs")
                    and str(p.relative_to(TESTS)) not in listed | NOT_TESTS and p.name.startswith(("test_", "run_", "smoke", "integ")))
    build()
    print(f"Pi code:  {PI}\nWork dir: {WORK}\n")
    tally = {"PASS": 0, "FAIL": 0, "STALE": 0, "FIXED": 0, "SKIP": 0}
    failures = []
    for suite, rel, how, status, note in TESTS_LIST:
        if suites and suite not in suites:
            continue
        miss = missing_sources(rel)
        if status == "skip" or miss:
            why = note or ("source never saved: " + ", ".join(miss))
            tally["SKIP"] += 1; print(f"SKIP   {rel:42} {why}"); continue
        ok, out, secs = run_one(rel, how)
        res = ("PASS" if ok else "FAIL") if status != "stale" else ("FIXED" if ok else "STALE")
        tally[res] += 1
        print(f"{res:6} {rel:42} {secs:5.1f} s" + (f"  ({note})" if note and res != "PASS" else ""))
        if res == "FAIL":
            failures.append((rel, out))
    for rel, out in failures:
        tail = "\n".join(out.strip().splitlines()[-25:])
        print(f"\n---- {rel} (last lines) ----\n{tail}")
    print("\n" + "  ".join(f"{k} {v}" for k, v in tally.items() if v))
    if strays:
        print("Not in run_all.py's list (add them): " + ", ".join(strays))
    return 1 if tally["FAIL"] else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
