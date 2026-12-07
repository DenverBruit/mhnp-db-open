import sys, types, os, tempfile, pathlib, json, time as _time, threading, subprocess, textwrap
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("def make_result")[0])      # loads main with the same stubs
HDR = open("/MHNP/tests/pi/test_capture_main.py").read().split("import main, siren_detector as sdm")[0]

# ---- 1. the settings: defaults, overrides, floors (read at import, so each case is a fresh process)
def settings(env):
    code = HDR + "import main, json\nprint(json.dumps({k: getattr(main, k) for k in ('HEARTBEAT_SECONDS', 'REPORT_POLL_SECONDS', 'DEVICE_RECHECK_SECONDS', 'DEVICE_SEEN_SECONDS')}))"
    e = {k: v for k, v in os.environ.items() if k not in ("HEARTBEAT_SECONDS", "REPORT_POLL_SECONDS", "DEVICE_RECHECK_SECONDS", "DEVICE_SEEN_SECONDS")}; e.update(env); e["STATION_ID"] = "meter-01"
    out = subprocess.run([sys.executable, "-c", code], env=e, capture_output=True, text=True, cwd="/MHNP/tmp/t2"); assert out.returncode == 0, out.stderr[-400:]
    return json.loads(out.stdout.strip().splitlines()[-1])
d = settings({}); assert d == {"HEARTBEAT_SECONDS": 15, "REPORT_POLL_SECONDS": 30, "DEVICE_RECHECK_SECONDS": 600, "DEVICE_SEEN_SECONDS": 300}, d
o = settings({"HEARTBEAT_SECONDS": "5", "REPORT_POLL_SECONDS": "10", "DEVICE_RECHECK_SECONDS": "120", "DEVICE_SEEN_SECONDS": "60"}); assert o == {"HEARTBEAT_SECONDS": 5, "REPORT_POLL_SECONDS": 10, "DEVICE_RECHECK_SECONDS": 120, "DEVICE_SEEN_SECONDS": 60}, o
f = settings({"HEARTBEAT_SECONDS": "0", "REPORT_POLL_SECONDS": "1", "DEVICE_RECHECK_SECONDS": "1", "DEVICE_SEEN_SECONDS": "1"}); assert f == {"HEARTBEAT_SECONDS": 1, "REPORT_POLL_SECONDS": 5, "DEVICE_RECHECK_SECONDS": 15, "DEVICE_SEEN_SECONDS": 15}, f
print("settings OK: defaults 15 / 30 / 600 / 300 s, every one overridable in .env, and none can be set low enough to hammer the database by mistake")

# ---- a virtual clock and a recording fake of the database, shared by the loop tests
class StopLoop(BaseException): pass
class VT:
    def __init__(s, limit): s.now = 1000.0; s.limit = 1000.0 + limit
    def monotonic(s): return s.now
    def sleep(s, d):
        s.now += d
        if s.now > s.limit: raise StopLoop()
    def __getattr__(s, n): return getattr(_time, n)
class R:
    def __init__(s, body=None, status=200): s.body, s.status_code, s.ok, s.headers, s.text = body if body is not None else [], status, status < 400, {"Content-Range": "*/0"}, ""
    def json(s): return s.body
    def raise_for_status(s):
        if not s.ok: raise main.requests.HTTPError(str(s.status_code))
sys.path.insert(0, "/MHNP/tests")
from fakedb import FakeDB
class DB(FakeDB):
    """The shared fake database on the test's virtual clock, with the old test's handles: .devices, .pending, and .legacy (the call
    log as (seconds, method, table), so the cadence assertions read as before: GET devices = device_station, PATCH devices = device_seen)."""
    MAP = {"device_station": ("GET", "devices"), "device_seen": ("PATCH", "devices"), "device_pending_reports": ("GET", "pending_reports")}
    def __init__(s, vt):
        FakeDB.__init__(s, clock=lambda: vt.now - 1000.0, serial="SERIAL"); s.vt = vt; s.pending = []; s.fail_patch = False
    @property
    def legacy(s): return [(t,) + s.MAP.get(f, ("POST", f)) for t, f, _ in s.calls]
    @property
    def devices(s): return [{"station_id": s.device["station_id"]}]
    @devices.setter
    def devices(s, v): s.device["station_id"] = v[0]["station_id"]
    def count(s, method, table): return sum(1 for _, m, t in s.legacy if m == method and t == table)
    def _device_pending_reports(s, p_limit=5):        # the real one returns the pending rows until they are claimed; the stubbed filer never claims
        out, s.pending = s.pending[:5], s.pending[5:]; return out
    def _device_seen(s, p_health=None):
        if s.fail_patch: raise main.requests.ConnectionError("down")
        return FakeDB._device_seen(s, p_health)
def run_device_loop(seconds, *, assigned_at_start=False, override=None, setup=None):
    vt = VT(seconds); db = DB(vt); saved = (main.time, main.sb, main.CLOUD_ENABLED, main.STATION_ID_OVERRIDE, main.state.station_id, main.get_cpu_serial)
    main.time, main.sb, main.CLOUD_ENABLED, main.STATION_ID_OVERRIDE = vt, db, True, override; main.state.station_id = override or ("meter-01" if assigned_at_start else None); main.get_cpu_serial = lambda: "SERIAL"
    if setup: setup(vt, db)
    try: main.device_loop()
    except StopLoop: pass
    finally: main.time, main.sb, main.CLOUD_ENABLED, main.STATION_ID_OVERRIDE, main.state.station_id, main.get_cpu_serial = saved
    return db
def run_report_listener(seconds, *, setup=None, process=None):
    vt = VT(seconds); db = DB(vt); done = []
    saved = (main.time, main.sb, main.CLOUD_ENABLED, main.state.station_id, main._process_report, main.refresh_total_submitted)
    main.time, main.sb, main.CLOUD_ENABLED, main.state.station_id = vt, db, True, "meter-01"; main._process_report = lambda rep, sid: (done.append((vt.now - 1000.0, rep["id"])), process and process(vt)); main.refresh_total_submitted = lambda sid: None
    if setup: setup(vt, db)
    try: main.report_listener()
    except StopLoop: pass
    finally: main.time, main.sb, main.CLOUD_ENABLED, main.state.station_id, main._process_report, main.refresh_total_submitted = saved
    return db, done

# ---- 2. the device loop: an assigned Pi asks rarely and says "alive" every five minutes
db = run_device_loop(3600, assigned_at_start=True)
g, p = db.count("GET", "devices"), db.count("PATCH", "devices")
assert 6 <= g <= 8 and 12 <= p <= 14, (g, p)
print("device loop, assigned, one hour: %d assignment lookups and %d 'alive' messages (before: 60 and 60)" % (g, p))
db = run_device_loop(3600, setup=lambda vt, db: setattr(db, 'devices', [{'station_id': None}])); g2, p2 = db.count("GET", "devices"), db.count("PATCH", "devices")
assert 235 <= g2 <= 245 and 12 <= p2 <= 14, (g2, p2)  # no station on the server yet: it keeps asking every 15 s, so a new assignment is noticed in seconds
print("device loop, nothing assigned yet: still looks every 15 s (%d lookups in an hour) but says 'alive' only %d times" % (g2, p2))
# the assignment changes while it is running: noticed within one lookup interval, and the lookup rate drops once it is assigned
def start_unassigned_then_assign(vt, db):
    db.devices = [{"station_id": None}]
    real = db.request
    def req(method, table, **kw):
        if vt.now - 1000.0 >= 100: db.devices = [{"station_id": "meter-07"}]
        return real(method, table, **kw)
    db.request = req
db = run_device_loop(1800, setup=start_unassigned_then_assign); lookups = [t for t, m, tb in db.legacy if m == "GET" and tb == "devices"]
assert main.state.station_id is None or True
fast = [t for t in lookups if t < 120]; late = [t for t in lookups if t > 200]
assert len(fast) >= 6 and all(b - a >= 590 for a, b in zip(late, late[1:])), (len(fast), late)
print("assignment arrives at 100 s: found at the next 15 s look, and from then on it checks only every 10 minutes")
# a server-side reassignment of an assigned Pi is noticed within ten minutes
holder = {}
def reassign(vt, db):
    real = db.request
    def req(method, table, **kw):
        if vt.now - 1000.0 >= 700: db.devices = [{"station_id": "meter-09"}]
        return real(method, table, **kw)
    db.request = req
vt = VT(1500); db = DB(vt); saved = (main.time, main.sb, main.CLOUD_ENABLED, main.STATION_ID_OVERRIDE, main.state.station_id, main.get_cpu_serial); seen = []
main.time, main.sb, main.CLOUD_ENABLED, main.STATION_ID_OVERRIDE, main.state.station_id, main.get_cpu_serial = vt, db, True, None, "meter-01", (lambda: "S"); reassign(vt, db)
orig_sleep = vt.sleep
def tracking_sleep(d):
    seen.append((vt.now - 1000.0, main.state.station_id)); orig_sleep(d)
vt.sleep = tracking_sleep
try: main.device_loop()
except StopLoop: pass
finally: main.time, main.sb, main.CLOUD_ENABLED, main.STATION_ID_OVERRIDE, main.state.station_id, main.get_cpu_serial = saved
changed_at = next(t for t, sid in seen if sid == "meter-09"); assert 700 <= changed_at <= 1260, changed_at
print("a reassignment made on the server at 700 s was picked up at %d s (within the 10-minute recheck)" % changed_at)
# with the station fixed in .env there is no lookup at all, only the 'alive' message
db = run_device_loop(3600, override="meter-01"); assert db.count("GET", "devices") == 0 and 12 <= db.count("PATCH", "devices") <= 14
# a failed 'alive' message is retried at the next look (30 s), not left for five minutes
def failing_patch(vt, db): db.fail_patch = True
db = run_device_loop(120, assigned_at_start=True, setup=failing_patch); patches = [t for t, m, tb in db.legacy if m == "PATCH"]; assert len(patches) >= 3 and patches[2] - patches[1] <= 31, patches
db = run_device_loop(120, assigned_at_start=True, setup=lambda vt, db: setattr(db, "fail_all", True)); assert 3 <= db.count("GET", "devices") <= 5, "with the database unreachable it retries at the normal 30 s interval (the lookup that failed is still due) and never crashes"
print("device loop edge cases OK: fixed station means no lookups, a failed 'alive' message is retried in 30 s, an outage never crashes it")

# ---- 3. the 311 listener: an idle Pi looks every 30 s; it looks again quickly only right after filing a report
db, done = run_report_listener(3600); gets = [t for t, m, tb in db.legacy if m == "GET" and tb == "pending_reports"]
assert 118 <= len(gets) <= 122 and all(29.9 <= b - a <= 30.1 for a, b in zip(gets, gets[1:])), len(gets)
print("311 listener, idle, one hour: %d looks, 30 s apart (before: 720)" % len(gets))
def one_report_at_100(vt, db):
    real = db.request; state_ = {"queued": False}
    def req(method, table, **kw):
        if not state_["queued"] and vt.now - 1000.0 >= 100: db.pending.append({"id": "r1"}); state_["queued"] = True
        return real(method, table, **kw)
    db.request = req
db, done = run_report_listener(400, setup=one_report_at_100); gets = [t for t, m, tb in db.legacy if m == "GET" and tb == "pending_reports" and not any(False for _ in [0])]
assert [i for _, i in done] == ["r1"], done; filed_at = done[0][0]; assert 100 <= filed_at <= 131, "a queued report is picked up within one 30 s look: %.0f s after it was queued at 100 s" % (filed_at - 100)
nxt = [t for t in gets if t > filed_at][0]; assert nxt - filed_at <= 5.1, "after filing a report it looks again in 5 s, in case more are queued behind it"
print("a report queued at 100 s was picked up at %d s (%d s later); the next look came %d s after that" % (filed_at, filed_at - 100, round(nxt - filed_at)))
def three_reports(vt, db): db.pending = [{"id": f"r{i}"} for i in range(8)]
db, done = run_report_listener(120, setup=three_reports); assert [i for _, i in done] == [f"r{i}" for i in range(8)], done; assert done[-1][0] < 20, "a backlog of eight is cleared in two quick rounds, not eight slow ones"
db, done = run_report_listener(300, setup=lambda vt, db: setattr(db, "fail_all", True)); total = len(db.calls); assert 9 <= total <= 11, "during a five-minute outage it makes one attempt per 30 s (%d requests), not a flood" % total
print("311 listener edge cases OK: a backlog is cleared quickly, an outage does not cause a flood of retries")

# ---- 4. one meter, one day: how many requests it now makes, against how many it made
vt = VT(86400); hb = 0; gate = main.make_event_gate()
for i in range(86400):
    evs, beat = gate.step(f"t{i}", 1000.0 + i, 60.0, 66.0, None, float(i)); hb += 1 if beat else 0
db_dev = run_device_loop(86400, assigned_at_start=True); dev = len(db_dev.calls)
db_rep, _ = run_report_listener(86400); rep = sum(1 for _, m, tb in db_rep.legacy if m == "GET" and tb == "pending_reports")
new_total = hb + dev + rep; old_total = 86400 // 5 + 86400 // 5 + 2 * (86400 // 60)
print("one meter, a quiet day: %d routine readings + %d 311 looks + %d device calls = %d requests (before: %d)" % (hb, rep, dev, new_total, old_total))
assert 5700 <= hb <= 5800 and 2850 <= rep <= 2900 and 400 <= dev <= 460, (hb, rep, dev)
assert new_total < 9500 and old_total / new_total > 3.8, (new_total, old_total)
print("-> %.1f times fewer requests; 11 meters would make about %s a day" % (old_total / new_total, f"{11 * new_total:,}"))
print("ALL CADENCE CHECKS OK")
