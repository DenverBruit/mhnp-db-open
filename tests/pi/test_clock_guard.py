# Clock guard: a Pi that boots after a power cut with its clock hours behind, records events, then NTP sets the clock.
# Runs the REAL sensor_loop and exceedance_worker on virtual time. Checks that nothing uploads while the clock is wrong,
# that every held event ends up with its TRUE time, and that events from an earlier boot are held back for good.
import sys, types, os, tempfile, pathlib, json, time as _time, threading, sqlite3, queue, subprocess
from datetime import datetime, timedelta, timezone
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("def make_result")[0])      # loads main with the same stubs

TRUE_OFFSET = datetime(2026, 10, 9, 14, 0, tzinfo=timezone.utc).timestamp()   # real wall time = monotonic + this
FAKE_OFFSET = TRUE_OFFSET - 3 * 3600                                           # the Pi's clock after the power cut: 3 h behind
JUMP_AT = 40.0        # NTP sets the clock 40 s after boot...
DETECT_AT = 44.0      # ...and ClockWatch notices 4 s later (it polls every 5 s)

Q = (60, 66)
def vehicle(peak_c=94, peak_a=73, w=3):
    return [(peak_a - 3 * (w - i), peak_c - 4 * (w - i)) for i in range(w)] + [(peak_a, peak_c)] + [(peak_a - 3 * (i + 1), peak_c - 4 * (i + 1)) for i in range(w)]
# seconds: 0-5 quiet | 6-12 event A | quiet | 34-40+ event B still open when the clock jumps | 41-43 event C (clock right, not yet noticed)
SCRIPT = [Q] * 6 + vehicle() + [Q] * 21 + [(73, 94)] * 6 + [(73, 94)] * 3 + [Q] * 4 + [Q] * 8 + vehicle(peak_c=96) + [Q] * 20

class StopLoop(BaseException): pass
class VirtualTime:
    def __init__(s): s.now = 0.0
    def monotonic(s): return s.now
    def time(s): return s.now + (TRUE_OFFSET if s.now >= JUMP_AT else FAKE_OFFSET)
    def sleep(s, d): s.now += max(0.0, d)
    def __getattr__(s, name): return getattr(_time, name)
vt = VirtualTime()

class FakeClock:
    boot_id = "boot-B"
    @property
    def synced(s): return vt.now >= DETECT_AT

recorded_at = {}   # ts string -> monotonic second it was taken
def fake_utc_now():
    dt = datetime.fromtimestamp(vt.time(), timezone.utc); recorded_at[main.iso_utc(dt)] = vt.now; return dt

idx = {"i": 0, "reads": 0}
class FakeSensor:
    def __init__(s, bus, addr): s.is_open = True
    def open(s): s.is_open = True
    def close(s): s.is_open = False
    def read_fast(s):
        i = idx["i"]
        if i >= len(SCRIPT): raise StopLoop()
        pair = SCRIPT[i]; idx["reads"] += 1
        if idx["reads"] % 4 == 0: idx["i"] += 1
        return pair

main.DB_PATH = pathlib.Path(tempfile.mkdtemp()) / "clock.db"; main.init_db()
# a row left over from an EARLIER boot whose clock was never set (power cut twice before NTP)
main.log_exceedance("2026-10-09T09:00:00.000+00:00", 90, 95, False, "A", clock_ok=False, mono=12.0)
with main.db() as c: c.execute("UPDATE exceedances SET boot_id = 'boot-A'")

main.SoundSensor, main.time, main.EVENT_MODE, main.siren_detector, main.clock = FakeSensor, vt, "episode", None, FakeClock()
main.utc_now = fake_utc_now
beats_at = []
def target():
    try: main.sensor_loop()
    except StopLoop: pass
# capture pushes with the virtual second they were queued at
real_enqueue = main.enqueue_push
def spy_push(**kw):
    beats_at.append((vt.now, kw)); return True
main.enqueue_push = spy_push
th = threading.Thread(target=target); th.start(); th.join(30); assert not th.is_alive()
events = []
while not main.exceedance_queue.empty(): events.append(main.exceedance_queue.get_nowait()); main.exceedance_queue.task_done()
assert len(events) == 4, [(e["ts"], e["reason"]) for e in events]
A, B, C, D = events      # C: the same sound carrying on after the jump becomes a new event on the right clock
assert [e["clock_ok"] for e in events] == [False, False, True, True], [e["clock_ok"] for e in events]
assert C["ts"].startswith("2026-10-09T14:") and D["ts"].startswith("2026-10-09T14:")
assert B["reason"] == "gap", B["reason"]        # the jump forward closed the event that was open across it
assert A["ts"].startswith("2026-10-09T11:") and B["ts"].startswith("2026-10-09T11:"), (A["ts"], B["ts"])   # stamped on the wrong (old) clock
heartbeat_times = [t for t, kw in beats_at if kw.get("event_class") is None]
assert heartbeat_times and min(heartbeat_times) >= DETECT_AT, heartbeat_times[:3]
print(f"sensor loop OK: 4 events ({A['ts'][11:19]}, {B['ts'][11:19]} on the old clock; {C['ts'][11:19]}, {D['ts'][11:19]} after it was set); "
      f"first routine reading only at {min(heartbeat_times):.0f} s, after the clock was confirmed")

# every event's monotonic position must be the second it was recorded
for e in events:
    assert abs(e["mono"] - recorded_at[e["ts"]]) < 1e-6, (e["ts"], e["mono"], recorded_at[e["ts"]])
print("monotonic positions OK, including the event that closed on the jump itself")

# exceedance worker: held events go to SQLite only; the confirmed one uploads at once
beats_at.clear()
main.time = vt
w = threading.Thread(target=main.exceedance_worker, daemon=True); w.start()
for e in events: main.exceedance_queue.put(e)
main.exceedance_queue.join()
pushed = [kw for t, kw in beats_at]
assert [p["ts"] for p in pushed] == [C["ts"], D["ts"]], pushed
with main.db() as c:
    rows = c.execute("SELECT id, timestamp, clock_ok, mono, boot_id FROM exceedances ORDER BY id").fetchall()
assert [r[2] for r in rows] == [0, 0, 0, 1, 1], rows
assert rows[1][4] == "boot-B" and rows[3][3] is None, rows
print("worker OK: the two events on the wrong clock wait in SQLite, the confirmed ones upload straight away")

# resync must not touch held rows before correction
with main.db() as c:
    pending = c.execute("SELECT id FROM exceedances WHERE synced = 0 AND COALESCE(clock_ok, 1) = 1").fetchall()
assert [p[0] for p in pending] == [rows[3][0], rows[4][0]], pending

# later: correct the times
vt.now = 600.0
main.fix_presync_times()
with main.db() as c:
    rows = c.execute("SELECT timestamp, clock_ok FROM exceedances ORDER BY id").fetchall()
assert rows[0][1] == -1 and rows[0][0] == "2026-10-09T09:00:00.000+00:00", rows[0]
for (ts, ok), e in zip(rows[1:3], (A, B)):
    true = datetime.fromtimestamp(recorded_at[e["ts"]] + TRUE_OFFSET, timezone.utc)
    got = datetime.fromisoformat(ts)
    assert ok == 1 and abs((got - true).total_seconds()) < 0.01, (ts, true)
    print(f"  {e['ts'][11:23]} (old clock) -> {ts[11:23]} (true time {true.isoformat()[11:23]})")
assert rows[3] == (C["ts"], 1) and rows[4] == (D["ts"], 1)
main.fix_presync_times()   # idempotent
with main.db() as c:
    assert c.execute("SELECT timestamp FROM exceedances ORDER BY id").fetchall()[1][0] == rows[1][0]
print("correction OK: held events get their true times; the earlier-boot row is kept back (clock_ok = -1); running it again changes nothing")

# ClockWatch itself
cw = main.ClockWatch(enabled=False); assert cw.synced
cw = main.ClockWatch(enabled=True, every=0)
cw.SYNC_FLAG = pathlib.Path("/nonexistent/flag")
orig_run = main.subprocess.run
main.time = _time
answers = iter(["no\n", "no\n", "yes\n"])
main.subprocess.run = lambda *a, **k: types.SimpleNamespace(returncode=0, stdout=next(answers))
assert not cw.synced and not cw.synced and cw.synced and cw.synced   # latches once set
def boom(*a, **k): raise FileNotFoundError("timedatectl")
main.subprocess.run = boom
cw2 = main.ClockWatch(enabled=True, every=0); cw2.SYNC_FLAG = pathlib.Path("/nonexistent/flag"); assert cw2.synced   # no systemd: trust
flag = pathlib.Path(tempfile.mkdtemp()) / "synchronized"; flag.touch()
cw3 = main.ClockWatch(enabled=True, every=0); cw3.SYNC_FLAG = flag; assert cw3.synced
main.subprocess.run = orig_run
print("ClockWatch OK: timedatectl no/no/yes latches; the timesyncd flag file is enough; no systemd means trust the clock; CLOCK_GUARD=0 skips it")

# resync and device loop respect the guard
main.clock = types.SimpleNamespace(synced=False, boot_id="x")
calls = []
main.sb.request = lambda *a, **k: calls.append(a) or types.SimpleNamespace(status_code=204, ok=True, raise_for_status=lambda: None, json=lambda: [{"station_id": "meter-01"}], text="")
main.state.station_id = "meter-01"
class Once(BaseException): pass
main.time = types.SimpleNamespace(monotonic=_time.monotonic, time=_time.time, sleep=lambda d: (_ for _ in ()).throw(Once()))
for fn in (main.device_loop, main.resync_offline_records):
    try: fn()
    except Once: pass
assert not any(a[0] == "PATCH" and a[1] == "devices" for a in calls), calls
assert not any(a[0] == "POST" for a in calls), calls
print("guard OK: no 'alive' message and no resync uploads while the clock is unconfirmed")
print("ALL CLOCK GUARD CHECKS OK")
os._exit(0)
