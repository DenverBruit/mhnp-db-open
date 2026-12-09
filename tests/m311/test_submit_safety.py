# 311 submission safety: denver_311.py against the mock form (real Chromium), then main.py's report handling with a fake Supabase.
# Run from a folder holding main.py, denver_311.py, siren_detector.py and the tests' form.html (path set in FORM below).
import os, sys, logging, tempfile, types, json, pathlib
HERE = pathlib.Path(__file__).resolve().parent
FORM = pathlib.Path(os.environ.get("MOCK_FORM", HERE / "form.html")).resolve()
logging.basicConfig(level=logging.WARNING)
os.environ.update(REPORT_DIR=tempfile.mkdtemp(), REPORTER_EMAIL="team@example.org")
sys.path[:0] = [str(HERE), str(HERE.parents[2])]   # here, or the project folder when run from Project-Handoff/tests/m311
import denver_311 as d
d.STEP_TIMEOUT_MS = 3000
ADDR = "1250 Federal Blvd, Denver, CO 80211"

def run(behave, **kw):
    d.DENVER_311_URL = f"file://{FORM}?behave={behave}"
    return d._file_report("test description", ADDR, f"t_{behave}", **kw)

# count real clicks on Submit Case (the mock counts them in window.__submits)
clicks = {}
orig_pw = d.sync_playwright
class Spy:
    def __enter__(self):
        self.cm = orig_pw(); p = self.cm.__enter__(); real = p.chromium.launch
        def launch(**k):
            b = real(**k); rn = b.new_context
            def new_context(**k2):
                c = rn(**k2); rp = c.new_page
                def new_page():
                    pg = rp(); clicks["page"] = pg; return pg
                c.new_page = new_page
                rc = c.close
                def close():
                    try: clicks["n"] = clicks["page"].evaluate("window.__submits || 0")
                    except Exception: clicks["n"] = "?"
                    return rc()
                c.close = close
                return c
            b.new_context = new_context; return b
        p.chromium.launch = launch; return p
    def __exit__(self, *a): return self.cm.__exit__(*a)
d.sync_playwright = Spy

calls = []
ok, msg, out = run("ok", before_submit=lambda: calls.append("hook") or True)
assert (ok, out, clicks["n"], calls) == (True, "completed", 1, ["hook"]) and "Case 25-00012345" in msg, (ok, out, msg)
print("ok              -> completed, hook called once before the single click")

ok, msg, out = run("ok", before_submit=lambda: False)
assert (ok, out, clicks["n"]) == (False, "failed", 0) and "NOT submitted" in msg, (out, msg, clicks)
def boom(): raise RuntimeError("db down")
ok, msg, out = run("ok", before_submit=boom)
assert (ok, out, clicks["n"]) == (False, "failed", 0), (out, msg)
print("hook fails      -> failed, Submit Case never clicked (0 clicks), safe to retry")

ok, msg, out = run("stuck")
assert (ok, out, clicks["n"]) == (False, "unconfirmed", 1) and "check before filing again" in msg, (out, msg)
print("no confirmation -> unconfirmed")

d.CONFIRM_WAIT_MS = 8_000
ok, msg, out = run("slow_confirm")      # the button hides, the review text stays 3 s, then the confirmation arrives: the number is read
assert (ok, out) == (True, "completed") and "Case 25-00012345" in msg, (out, msg)
ok, msg, out = run("sending_forever")   # the button hides but the page never moves on: unconfirmed (never refiled), not "completed"
assert (ok, out, clicks["n"]) == (False, "unconfirmed", 1) and "check before filing again" in msg, (out, msg, clicks)
print("slow confirmation read; a page stuck on the review step -> unconfirmed")
ok, msg, out = run("no_case_number")
assert (ok, out) == (True, "completed")
ok, msg, out = run("bad_address")
assert (ok, out, clicks["n"]) == (False, "failed", 0) and "Nothing was submitted" in msg, (out, msg)
ok, msg, out = run("no_results")
assert (ok, out, clicks["n"]) == (False, "failed", 0) and "no match" in msg, (out, msg)
ok, msg, out = run("short_only")      # the list appears only for "number street" typed key by key: the retry finds it and files
assert (ok, out, clicks["n"]) == (True, "completed", 1), (out, msg, clicks)
ok, msg, out = run("new_markup")      # the suggestion list is in markup the selectors do not know: found by its text
assert (ok, out, clicks["n"]) == (True, "completed", 1), (out, msg, clicks)
ok, msg, out = run("hidden_first")      # a hidden duplicate in front of the real list is ignored
assert (ok, out, clicks["n"]) == (True, "completed", 1), (out, msg, clicks)
ok, msg, out = run("no_list")           # never any suggestion: fails safely, and the message says what the page holds
assert (ok, out, clicks["n"]) == (False, "failed", 0) and "no address suggestions" in msg and "Page: no element has the number and street" in msg, (out, msg)
assert len(msg.split(" Screenshot:")[0]) < 230, len(msg)      # the whole message (with the real screenshot path) stays inside the database's 300 characters
ok, msg, out = run("missing_subcat")
assert (ok, out, clicks["n"]) == (False, "failed", 0), (out, msg)
ok, msg, out = run("phone_only")
assert (ok, out, clicks["n"]) == (False, "failed", 0) and "phone call" in msg, (out, msg)
ok, msg, out = run("no_terms")
assert (ok, out) == (True, "completed"), (out, msg)
ok, msg, out = run("ok", mode="review")
assert (ok, out, clicks["n"]) == (False, "failed", 0)
print("no case number  -> completed; bad address / no results / missing subcategory / phone-only / review -> failed with 0 clicks")

# an error AFTER the click (here: reading the confirmation page blows up) must be unconfirmed, not failed
real_find = d.find_case_number
d.find_case_number = lambda t: (_ for _ in ()).throw(RuntimeError("page vanished"))
ok, msg, out = run("ok")
d.find_case_number = real_find
assert (ok, out, clicks["n"]) == (False, "unconfirmed", 1) and "may or may not exist" in msg, (out, msg)
print("error after click -> unconfirmed (never reported as a safe-to-retry failure)")

t = d.build_summary_description(summary_date="2026-10-13", address="", total_count=12, lf_count=7, peak_db=101.3,
    peak_window="10:00 PM - 11:00 PM", location_desc=d.stretch_phrase("Federal Blvd", "W 32nd Ave to W 38th Ave"))
assert len(t) <= 495 and d.EVIDENCE_URL in t, (len(t), t)
print(f"report text fits Denver's 500-character box ({len(t)} chars) and keeps the data link")
assert d.submit_daily_summary_report(0, lf_count=0)[2] == "failed"
assert d.submit_daily_summary_report(3, location_address="")[2] == "failed"
print("public API returns three values")

if os.environ.get("SKIP_MAIN"): print("311 FORM CHECKS OK (main.py part skipped)"); os._exit(0)
# ---------------- main.py: statuses written to Supabase ----------------
exec(open(os.environ.get("CAPTURE_HARNESS", "/MHNP/tests/pi/test_capture_main.py")).read().split("import main, siren_detector as sdm")[0])
import main
main.DB_PATH = pathlib.Path(tempfile.mkdtemp()) / "t.db"; main.init_db()

sys.path.insert(0, "/MHNP/tests")
from fakedb import FakeDB      # the shared fake database: the device_* functions with the same rules as the SQL

def set_rows(*rows):
    """Replace the 311 queue: (id, station, status) per row."""
    db.reports.clear(); db.history.clear(); db.fail_on_clear()
    for i, st, status in rows: db.add_report(i, station=st, status=status)

db = FakeDB(); main.sb = db
main.today_summary = lambda: {"count": 3, "lf_count": 1, "date": "2026-10-09", "peak_dba": 91.0, "peak_window": "10 PM"}
main.get_station_metadata = lambda sid, force=False: {"address": ADDR, "report_location": ADDR, "name": "Federal"}
main.MAX_311_REPORTS_PER_DAY = 0; main.SUBMIT_311 = True
main.refresh_total_submitted = lambda sid: None

def fake_submit(outcome, click=True):
    def f(**kw):
        if click and not kw["before_submit"]():
            return False, "not submitted", "failed"
        seen_status.append(db.report(1)["status"])
        return (outcome == "completed"), f"result {outcome}", outcome
    return f

for outcome in ("completed", "failed", "unconfirmed"):
    set_rows((1, "meter-01", "pending")); seen_status = []
    main.submit_daily_summary_report = fake_submit(outcome)
    main._process_report(dict(db.report(1)), "meter-01")
    assert seen_status == ["submitting"] and db.report(1)["status"] == outcome, (outcome, seen_status, db.report(1))
print("main.py: the row is 'submitting' while the form is submitted; the final status is completed / failed / unconfirmed")

set_rows((1, "meter-01", "pending")); db.fail_on("device_report_step", lambda a: a["p_to"] == "submitting", status=400); clicked = []
def submit_checks_hook(**kw):
    if not kw["before_submit"](): return False, "not submitted", "failed"
    clicked.append(1); return True, "x", "completed"
main.submit_daily_summary_report = submit_checks_hook
main._process_report(dict(db.report(1)), "meter-01")
assert not clicked and db.report(1)["status"] == "failed", db.report(1)
db.fail_on_clear()
print("main.py: if 'submitting' cannot be saved (e.g. the SQL was not run yet), nothing is submitted and the report is 'failed'")

# the case number on a completed report is saved with it; with an older database (no p_case_number yet) the outcome is still saved
set_rows((1, "meter-01", "pending"))
main.submit_daily_summary_report = lambda **kw: (kw["before_submit"]() and True, "Submitted. Case 25-0012345. Screenshot: x", "completed")
main._process_report(dict(db.report(1)), "meter-01")
assert db.report(1)["status"] == "completed" and db.report(1)["case_number"] == "25-0012345", db.report(1)
set_rows((1, "meter-01", "pending")); db.fail_on("device_report_finish", lambda a: "p_case_number" in a, status=404)
main._process_report(dict(db.report(1)), "meter-01")
assert db.report(1)["status"] == "completed" and not db.report(1).get("case_number"), db.report(1)
db.fail_on_clear()
set_rows((1, "meter-01", "pending"))
main.submit_daily_summary_report = fake_submit("failed")
main._process_report(dict(db.report(1)), "meter-01")
assert db.report(1)["status"] == "failed" and not db.report(1).get("case_number")
print("main.py: the case number is saved with a completed report; an older database still records the outcome")

set_rows((1, "meter-01", "pending"))
main.submit_daily_summary_report = lambda **kw: (_ for _ in ()).throw(RuntimeError("chromium died"))
main._process_report(dict(db.report(1)), "meter-01")
assert db.report(1)["status"] == "unconfirmed", db.report(1)
set_rows((1, "meter-01", "pending"))
main.submit_daily_summary_report = lambda **kw: (False, "old module")       # an old denver_311.py
main._process_report(dict(db.report(1)), "meter-01")
assert db.report(1)["status"] == "unconfirmed"
print("main.py: a crash inside the 311 module, or an old 2-value module failing, is treated as unconfirmed (never retried)")

# startup after a power cut: one row was mid-submission, one had only been claimed
set_rows((1, "meter-01", "submitting"), (2, "meter-01", "processing"), (3, "meter-02", "submitting"))
processed = []
main._process_report = lambda r, sid: processed.append((r["id"], r["status"]))
main.CLOUD_ENABLED = True; main.state.station_id = "meter-01"; main.clock = types.SimpleNamespace(synced=True)
class Once(BaseException): pass
saved_time = main.time
main.time = types.SimpleNamespace(sleep=lambda s: (_ for _ in ()).throw(Once()), monotonic=saved_time.monotonic, time=saved_time.time)
try: main.report_listener()
except Once: pass
main.time = saved_time
assert db.report(1)["status"] == "unconfirmed" and "restarted while submitting" in db.report(1)["message"], db.report(1)
assert db.report(2)["status"] == "pending" and db.report(3)["status"] == "submitting", db.rows
assert processed == [(2, "pending")], processed
print("restart: 'submitting' -> unconfirmed (NOT refiled), 'processing' -> pending and refiled, other stations untouched")
print("ALL 311 SAFETY CHECKS OK")
os._exit(0)
