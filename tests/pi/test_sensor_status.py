# Sensor status in the alive message (mhnp-pi PR "sensor-status", sql/devices_sensor_status.sql): runs the REAL sensor_loop on
# virtual time against a scripted sensor and checks what the meter would tell the database at each point:
#   a single bad second (the kind that comes and goes around a recovery) is not a spell;
#   a spell of all-zero readings (meter-01's mornings, Nov 2026) starts at its first failed second, once it lasts 10 s;
#   a sensor that can't even be opened keeps the same spell going and says why;
#   a valid reading ends the spell and keeps it as the latest finished one, with the last failure detail.
# Then: the fields go out with device_seen, and the SQL file has the columns and device_seen lines.
import sys, re, pathlib, tempfile, threading, time as _time
from datetime import datetime, timezone
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("def make_result")[0])      # loads main with the same stubs
sys.path.insert(0, "/MHNP/tests")
from fakedb import FakeDB

T0 = datetime(2026, 11, 27, 14, 50, tzinfo=timezone.utc).timestamp()   # 7:50 AM in Denver
class StopLoop(BaseException): pass
class VirtualTime:
    def __init__(s): s.now = 0.0
    def monotonic(s): return s.now
    def time(s): return T0 + s.now
    def sleep(s, d): s.now += max(0.0, d)
    def __getattr__(s, name): return getattr(_time, name)
vt = VirtualTime()
class FakeClock:
    boot_id = "boot-1"
    synced = True
main.utc_now = lambda: datetime.fromtimestamp(vt.time(), timezone.utc)
at = lambda sec: main.iso_utc(datetime.fromtimestamp(T0 + sec, timezone.utc))

# what the sensor does, by virtual second
ZEROS = "raw [0, 0, 0, 0, 0, 0] (dBA and dBC invalid)"
def phase(t):
    if t < 6: return "ok"
    if t < 7: return "bad"          # one bad second
    if t < 12: return "ok"
    if t < 45: return "bad"         # a spell of zeros (the sensor answers, but says its readings aren't valid)
    if t < 60: return "nobus"       # then it can't even be opened
    if t < 75: return "ok"          # and it comes back
    raise StopLoop()

snaps = {}
def snap(label, when):
    if vt.now >= when and label not in snaps:
        st = main.state
        snaps[label] = dict(ok=st.sensor_ok, since=st.sensor_bad_since, fail=st.sensor_last_fail, rc=st.sensor_reconnects,
                            spell=dict(st.sensor_last_spell))

class FakeSensor:
    def __init__(s, bus, addr): s.is_open = False; s.last_fail = None; s.last_z = None
    def open(s):
        if phase(vt.now) == "nobus": raise OSError(121, "Remote I/O error")
        s.is_open = True
    def close(s): s.is_open = False
    def read_fast(s):
        for label, when in (("after_glitch", 9), ("in_spell", 30), ("no_bus", 58), ("recovered", 70)): snap(label, when)
        p = phase(vt.now)
        if p == "ok":
            s.last_fail = None; return (62.0, 70.0)
        s.last_fail = ZEROS; return None

main.DB_PATH = pathlib.Path(tempfile.mkdtemp()) / "status.db"; main.init_db()
main.SoundSensor, main.time, main.EVENT_MODE, main.siren_detector, main.clock = FakeSensor, vt, "episode", None, FakeClock()
main.enqueue_push = lambda **kw: True
quiet = type("L", (), {"warning": lambda *a: None, "info": lambda *a: None, "error": lambda *a: None, "exception": lambda *a: None})()
main.log = quiet
def target():
    try: main.sensor_loop()
    except StopLoop: pass
th = threading.Thread(target=target); th.start(); th.join(60); assert not th.is_alive()

s = snaps["after_glitch"]
assert s["ok"] is True and s["since"] is None and not s["spell"], s           # one bad second: no spell
assert s["fail"] == ZEROS, s                                                   # but the detail is kept
print("one bad second is not a spell (its detail is kept)")
s = snaps["in_spell"]
assert s["ok"] is False and s["since"] == at(12) and s["rc"] >= 1 and s["fail"] == ZEROS, s
print(f"spell of zeros: bad since {s['since'][11:19]} (its first failed second), {s['rc']} reconnect(s), detail {s['fail']!r}")
s = snaps["no_bus"]
assert s["ok"] is False and s["since"] == at(12) and s["fail"].startswith("could not open:") and "Remote I/O" in s["fail"], s
assert s["rc"] > snaps["in_spell"]["rc"], s
print("sensor that can't be opened: same spell, says why")
s = snaps["recovered"]
assert s["ok"] is True and s["since"] is None and s["rc"] == 0, s
assert s["spell"]["from"] == at(12) and at(60) <= s["spell"]["to"] <= at(70), s["spell"]
assert s["fail"].startswith("could not open:"), s                             # the latest failure stays for reading later
print(f"recovered: last spell {s['spell']['from'][11:19]} to {s['spell']['to'][11:19]}, kept for the database")

# the alive message carries it, and FakeDB's device_seen keeps it
main._cpu_temp_c = lambda: 50.0; main._throttled = lambda: 0; main._fan_on = lambda: None; main._wifi_signal_dbm = lambda *a: -70
hw = main.HealthWatch(); hw.sample(); r = hw.report()
for k in ("sensor_ok", "sensor_bad_since", "sensor_last_fail", "sensor_reconnects", "sensor_last_bad_from", "sensor_last_bad_to"):
    assert k in r, k
assert r["sensor_ok"] is True and r["sensor_bad_since"] is None and r["sensor_last_bad_from"] == at(12), r
db = FakeDB(); main.sb = db
assert db.rpc("device_seen", p_health=r).ok and db.device["health"]["sensor_last_bad_from"] == at(12)
print("sent with device_seen")

# the SQL file: six columns, device_seen keeps them, a recovered meter clears bad_since, same grants, whats_installed knows it
sql = open("/MHNP/src/devices_sensor_status.sql").read()
for col, typ in (("sensor_ok", "boolean"), ("sensor_bad_since", "timestamptz"), ("sensor_last_fail", "text"),
                 ("sensor_reconnects", "integer"), ("sensor_last_bad_from", "timestamptz"), ("sensor_last_bad_to", "timestamptz")):
    assert f"add column if not exists {col} {typ}" in sql, col
    assert re.search(rf"{col}\s*=\s*case when p_health \? '{col}' then ", sql), col
for older in ("wifi_signal_min_dbm", "sensor_uid", "cal_source", "sensor_power_cycles"):   # nothing from wifi_signal.sql dropped
    assert re.search(rf"\n\s*{older}\s*=", sql), older
assert "grant execute on function public.device_seen(text, jsonb) to anon, authenticated, service_role" in sql
assert "revoke all on function public.device_seen(text, jsonb) from public" in sql
wi = open("/MHNP/src/whats_installed.sql").read()
assert "'devices_sensor_status.sql'" in wi and "'noise_daily.sql'" in wi and "'noise-daily'" in wi
print("devices_sensor_status.sql and whats_installed.sql OK")
