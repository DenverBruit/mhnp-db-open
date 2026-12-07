import sys, types, os, tempfile, pathlib
from datetime import timedelta
def stub(name, **attrs):
    m = types.ModuleType(name); m.__dict__.update(attrs); sys.modules[name] = m; return m
class FakeBus:
    def __init__(s, n): pass
    def read_byte_data(s,a,r): return 0xA0
    def write_byte_data(s,a,r,v): pass
    def read_i2c_block_data(s,a,r,n): return [85,5,92,10]
    present = set()
    def read_byte(s, a):
        if a in FakeBus.present: return 0
        raise OSError(121, 'Remote I/O error')
    def close(s): pass
stub("smbus2", SMBus=FakeBus); stub("dotenv", load_dotenv=lambda *a, **k: None)
class Flask:
    def __init__(s,n): s.config={}
    def route(s,*a,**k): return lambda f: f
stub("flask", Flask=Flask, jsonify=lambda x:x, render_template=lambda *a,**k:"")
class SocketIO:
    def __init__(s,*a,**k): pass
    def emit(s,*a,**k): pass
stub("flask_socketio", SocketIO=SocketIO)
os.environ["STATION_ID"]="meter-01"
STATION_EXTRA = {}
sys.path.insert(0, "/MHNP/tests")
from fakedb import FakeDB, TOKEN as DB_TOKEN        # the shared fake database (the device_* functions, same rules as the SQL)
class RpcFake:
    """For the small recording fakes below: sb.rpc(...) reaches their request() the way the real Supabase.rpc does."""
    def rpc(s, function, *, timeout=8, **args): return s.request("POST", "rpc/" + function, json={"p_token": DB_TOKEN, **args}, timeout=timeout)
def station_db():
    db = FakeDB(); set_station(db); return db
def set_station(db):
    db.stations["meter-01"] = dict({"id": "meter-01", "address": "123 Test St", "report_location": "123 Test St"}, **STATION_EXTRA)   # no name: the report then has none
import main
main.DB_PATH = pathlib.Path(tempfile.mkdtemp())/"t.db"; main.init_db()

# --- classification: 85 dBA limit, delta > 15, floor = either level >= 85 (the same cases the page's classifyEvent is tested with) ---
assert main.LF_DELTA_THRESHOLD == 15.0, "the default delta rule is 15 dB"
C = main.classify_event
cases = [((90,96),"A"), ((90,105.5),"A_LF"), ((84.9,100.5),"LF"), ((80,96.5),"LF"), ((70,84.9),None),   # below floor
         ((80,90),None), ((60,95),"LF"), ((84.9,85.0),None), ((85,85),"A"), ((85,100.1),"A_LF"), ((70,86),"LF"), ((75,85.0),None),
         # the old 10 dB rule flagged these; the 15 dB rule does not
         ((90,101.5),"A"), ((84.9,96),None), ((80,91),None), ((85,95.1),"A"), ((75,85.5),None),
         # exactly 15 dB is NOT more than 15, and just over it is
         ((90,105),"A"), ((78,93),None), ((78,93.1),"LF"), ((90,105.1),"A_LF")]
for (a,c),want in cases:
    got = C(a,c); assert got==want, (a,c,got,want)
print("classify_event OK (%d cases)" % len(cases))

# --- window record: pairs stay together, flagged beats loud, highest dBC wins ---
W = main.summarize_window
assert W([]) is None
assert W([(60,70),(62,71)]) == (62,71,None)                       # nothing flagged -> loudest dBA pair
r = W([(88,92),(70,98),(86,105)]); print("mixed window ->", r)
assert r == (86,105,"A_LF")                                        # highest-dBC flagged pair, levels never mixed
assert W([(88,92),(70,98)]) == (70,98,"LF")                        # LF pair beats a plain dBA pair when its dBC is higher (a 28 dB gap)
assert W([(88,92),(78,93)]) == (88,92,"A")                          # a gap of exactly 15 is not low-frequency: the plain dBA pair is the event
assert W([(90,96),(80,91)]) == (90,96,"A")
print("summarize_window OK")

# --- local counts: legacy rows (NULL class) count as dBA events, LF separate, sirens excluded ---
start,end = main.local_day_bounds_utc()
t = lambda h: main.iso_utc(start+timedelta(hours=h))
main.log_exceedance(t(10),90,95,False,"A"); main.log_exceedance(t(11),90,102,False,"A_LF")
main.log_exceedance(t(12),80,95,False,"LF"); main.log_exceedance(t(13),99,101,True,"A")   # siren
import sqlite3
with sqlite3.connect(main.DB_PATH) as c:   # a pre-migration row (no class)
    c.execute("INSERT INTO exceedances (timestamp,peak_dba,peak_dbc,synced,is_siren) VALUES (?,?,?,0,0)",(t(14),88,90))
assert main.count_exceedances(start,end)==3, main.count_exceedances(start,end)          # A, A_LF, legacy
assert main.today_lf_count()==1
assert main.today_count()==3 and main.today_summary()["count"]==3
print("counts OK: dBA-flagged=%d, LF-only=%d" % (main.today_count(), main.today_lf_count()))

# --- push payload ---
sent=[]
class R: ok=True; status_code=201; text=""
class SB(RpcFake):
    def request(s,method,table,**kw): sent.append(kw["json"]["p_row"]); return R()
main.sb=SB(); main.CLOUD_ENABLED=True; main.state.station_id="meter-01"
main.push_reading(80.0,95.0,"2026-09-29 12:00:00",is_siren=False,event_class="LF")
main.push_reading(60.0,70.0,"2026-09-29 12:00:05",is_siren=False,event_class=None)
print(sent[0]); print(sent[1])
assert sent[0]["event_class"]=="LF" and sent[0]["timestamp"].endswith("+00:00")
assert "event_class" not in sent[1]
assert all("is_exceedance" not in p for p in sent), "is_exceedance is generated in the database and must never be sent"
print("payload OK")

# --- sensor read: both levels valid, or nothing ---
s = main.SoundSensor(1,0x48); s.open()
assert s.read_fast()==(85.05,92.1)
s.bus.read_i2c_block_data=lambda a,r,n:[85,5,0,0]; assert s.read_fast() is None       # dBC not valid yet
s.bus.read_i2c_block_data=lambda a,r,n:[0,0,90,0]; assert s.read_fast() is None
print("sensor pair validation OK")

# --- report processing still uses dBA-flagged counts only ---
got={}
db = station_db(); [db.add_report(i) for i in (1, 2, 3)]
main.sb=db; main.submit_daily_summary_report=lambda **kw:(got.update(kw) or (True,"ok"))
main.LF_DELTA_THRESHOLD=15.0; main.MAX_311_REPORTS_PER_DAY=0     # no daily limit here (the real database counts completed reports now)
main._process_report({"id":1},"meter-01")
print("311 args:", {k:got[k] for k in ("total_count","peak_db")})
assert got["total_count"]==3 and got["peak_db"]==90     # LF-only event is not in the '>= 85 dBA' count
assert got["lf_count"]==1 and got["station_name"] is None and got["limit_dba"]==85.0 and got["lf_delta"]==15.0
print("311 extras:", {k:got[k] for k in ("lf_count","limit_dba","lf_delta")})
# a day with only low-frequency events is reportable; a day with nothing is not
import sqlite3
with sqlite3.connect(main.DB_PATH) as c: c.execute("DELETE FROM exceedances WHERE COALESCE(event_class,'A') IN ('A','A_LF')")
got.clear(); main._process_report({"id":2},"meter-01")
assert got["total_count"]==0 and got["lf_count"]==1, got
with sqlite3.connect(main.DB_PATH) as c: c.execute("DELETE FROM exceedances")
got.clear(); main._process_report({"id":3},"meter-01")
last=db.report(3)
assert not got and last["status"]=="rejected" and "No flagged events" in last["message"], (got,last)
print("LF-only day reportable, empty day rejected OK")
# --- persistent upload errors are logged once a minute, not every heartbeat ---
import logging
records=[]
class Cap(logging.Handler):
    def emit(self, r): records.append(r.getMessage())
h=Cap(); main.log.addHandler(h)
class BadResp: ok=False; status_code=400; text='{"code":"428C9"}'
class BadSB(RpcFake):
    def request(s,*a,**k): return BadResp()
main.sb=BadSB()
for _ in range(5): main.push_reading(60.0,70.0,"2026-09-29 12:00:10",is_siren=False,event_class=None)
assert len([r for r in records if "HTTP 400" in r])==1, records
print("throttled warnings OK")
# --- sensor VERSION mismatch: warn clearly, log the ID, skip the reset write ---
writes=[]
class OddBus(FakeBus):
    def read_byte_data(s,a,r): return 0x20
    def read_i2c_block_data(s,a,r,n): return [0xDE,0xAD,0xBE,0xEF] if r==1 else [85,5,92,10]
    def write_byte_data(s,a,r,v): writes.append((r,v))
main.smbus2.SMBus=OddBus; records.clear()
s2=main.SoundSensor(1,0x48); s2.open()
msg=[r for r in records if "VERSION" in r]; print(msg[0][:150])
assert writes==[] and "hardware v2, firmware v0" in msg[0] and "deadbeef" in msg[0] and "0xA0" in msg[0]
class GoodBus(OddBus):
    def read_byte_data(s,a,r): return 0xA0
main.smbus2.SMBus=GoodBus; records.clear(); writes.clear()
s3=main.SoundSensor(1,0x48); s3.open()
assert writes==[(9,0x1E),(5,0x5A)] and not [r for r in records if "warn" in r.lower()]   # stats reset, then the SCRATCH marker
print("VERSION handling OK")
# ================= audio labels =================
import json, time, sqlite3, queue as _q
labels = {"v": 1, "model": "yamnet", "scores": {"motorcycle": 0.41, "car": 0.2, "truck_bus": 0.02, "music": 0.01, "rail_air": 0.0, "vehicle": 0.3, "siren": 0.0, "impulse": 0.12},
          "top": [["Motorcycle", 0.41], ["Vehicle", 0.3], ["Car", 0.2]]}
class FakeDet:
    def __init__(s, result): s.result = result
    def classify(s, target_timestamp=None): return s.result
main.siren_detector = FakeDet({"is_siren": False, "audio_group": "motorcycle", "labels": labels})
main.state.audio_retry_at = 0.0
sent2 = []
class R2:
    def __init__(s, ok=True, status=201, text=""): s.ok = ok; s.status_code = status; s.text = text
class SBrec(RpcFake):
    def request(s, method, table, **kw): sent2.append(kw["json"]["p_row"]); return R2()
main.sb = SBrec(); main.CLOUD_ENABLED = True; main.state.station_id = "meter-01"
# 1) the worker stores the labels locally and uploads them as a JSON object
with sqlite3.connect(main.DB_PATH) as c: c.execute("DELETE FROM exceedances")
main.exceedance_queue.put({"ts": "2026-09-29T20:00:00.000+00:00", "epoch": time.time(), "dba": 80.0, "dbc": 95.0, "cls": "LF"})
import threading; t = threading.Thread(target=main.exceedance_worker, daemon=True); t.start()
for _ in range(100):
    if not main.push_queue.empty(): break
    time.sleep(0.02)
kw = main.push_queue.get_nowait(); main.push_reading(**kw)
assert kw["audio_group"] == "motorcycle" and json.loads(kw["audio_labels"]) == labels, kw
assert sent2[-1]["audio_group"] == "motorcycle" and sent2[-1]["audio_labels"] == labels and sent2[-1]["event_class"] == "LF", sent2[-1]
with sqlite3.connect(main.DB_PATH) as c: row = c.execute("SELECT audio_group, audio_labels FROM exceedances").fetchone()
assert row[0] == "motorcycle" and json.loads(row[1]) == labels
print("worker stores + uploads audio labels OK")
# 2) a siren event is grouped as 'siren'
main.siren_detector = FakeDet({"is_siren": True, "audio_group": "siren", "labels": labels})
main.exceedance_queue.put({"ts": "2026-09-29T20:01:00.000+00:00", "epoch": time.time(), "dba": 90.0, "dbc": 92.0, "cls": "A"})
for _ in range(100):
    if not main.push_queue.empty(): break
    time.sleep(0.02)
kw = main.push_queue.get_nowait(); assert kw["is_siren"] is True and kw["audio_group"] == "siren"
# 3) heartbeat rows never carry audio fields
sent2.clear(); main.push_reading(60.0, 70.0, "2026-09-29 12:00:00", is_siren=False, event_class=None)
assert "audio_group" not in sent2[0] and "audio_labels" not in sent2[0] and "event_class" not in sent2[0]
# 4) resync sends stored labels too
sent2.clear()
with sqlite3.connect(main.DB_PATH) as c:
    c.execute("DELETE FROM exceedances")
    c.execute("INSERT INTO exceedances (timestamp,peak_dba,peak_dbc,synced,is_siren,event_class,audio_group,audio_labels) VALUES ('2026-09-29 01:00:00',90,101,0,0,'A_LF','car',?)", (json.dumps(labels),))
    c.execute("INSERT INTO exceedances (timestamp,peak_dba,peak_dbc,synced,is_siren) VALUES ('2026-09-29 01:00:05',88,90,0,0)")   # legacy row without labels
with main.db() as conn:
    rows = conn.execute("SELECT id, peak_dba, peak_dbc, timestamp, is_siren, COALESCE(event_class, 'A'), audio_group, audio_labels FROM exceedances ORDER BY id").fetchall()
for row_id, dba, dbc, ts, sir, cls, g, lab in rows:
    main.push_reading(dba, dbc, ts, is_siren=bool(sir), event_class=cls, row_id=row_id, audio_group=g, audio_labels=lab)
assert sent2[0]["audio_group"] == "car" and sent2[0]["audio_labels"] == labels and "audio_group" not in sent2[1]
print("resync + legacy rows OK")
# 5) the database has no audio columns yet: events still upload, without labels, and we retry later
class OldDB(RpcFake):
    def __init__(s): s.calls = []
    def request(s, method, table, **kw):
        s.calls.append(dict(kw["json"]["p_row"]))
        if "audio_group" in kw["json"]["p_row"]: return R2(False, 400, '{"code":"PGRST204","message":"Could not find the \'audio_group\' column of \'noise_logs\' in the schema cache"}')
        return R2()
old = OldDB(); main.sb = old; main.state.audio_retry_at = 0.0
ok = main.push_reading(80.0, 95.0, "2026-09-29T20:05:00.000+00:00", is_siren=False, event_class="LF", audio_group="car", audio_labels=json.dumps(labels))
assert ok and len(old.calls) == 2 and "audio_group" in old.calls[0] and "audio_group" not in old.calls[1] and old.calls[1]["event_class"] == "LF"
assert main.state.audio_retry_at > time.monotonic() + 500
old.calls.clear(); assert main.push_reading(81.0, 96.0, "2026-09-29T20:06:00.000+00:00", is_siren=False, event_class="LF", audio_group="car", audio_labels=json.dumps(labels))
assert len(old.calls) == 1 and "audio_group" not in old.calls[0], "does not keep retrying the missing columns"
main.state.audio_retry_at = 0.0   # ten minutes later, after the SQL was run
class NewDB(RpcFake):
    def request(s, method, table, **kw): sent2.append(kw["json"]["p_row"]); return R2()
main.sb = NewDB(); sent2.clear(); main.push_reading(80.0, 95.0, "2026-09-29T20:20:00.000+00:00", is_siren=False, event_class="LF", audio_group="car", audio_labels=json.dumps(labels))
assert sent2[0]["audio_group"] == "car"
print("missing audio columns handled OK")
# ================= sensor open failures =================
import importlib, logging
main.smbus2.SMBus = FakeBus
records = []
class Cap2(logging.Handler):
    def emit(self, r): records.append(r.getMessage())
main.log.removeHandler(h)   # the earlier test's handler also appends to `records`, which double-counted every line
h2 = Cap2(); main.log.addHandler(h2)
e121 = OSError(121, "Remote I/O error")
FakeBus.present = set()
hint = main.sensor_hint(e121); print("nothing on bus ->", hint[:110])
assert "Nothing answered" in hint and "i2cdetect -y 1" in hint and "3V3, GND, SDA, SCL" in hint
FakeBus.present = {0x49}
hint = main.sensor_hint(e121); print("other address  ->", hint[:110])
assert "0x49" in hint and "0x48" in hint and "I2C_ADDRESS" in hint
FakeBus.present = {0x48}
assert "Something answers at 0x48" in main.sensor_hint(e121)
assert "raspi-config" in main.sensor_hint(FileNotFoundError(2, "No such file or directory")) and "reboot" in main.sensor_hint(FileNotFoundError(2, "x"))
class NoBus:
    def __init__(s, n): raise FileNotFoundError(2, "no bus")
main.smbus2.SMBus = NoBus; assert "is I2C enabled" in main.sensor_hint(e121); main.smbus2.SMBus = FakeBus
assert main.scan_i2c(1) == [0x48]
# logged once, then only every five minutes; a recovery resets it
records.clear(); main.state.sensor_warn_at = float("-inf"); FakeBus.present = set()
for _ in range(5): main.report_sensor_open_failure(e121)
assert len([r for r in records if "Cannot open sensor" in r]) == 1, records
assert "0x48 on I2C bus 1" in records[0] and "Remote I/O error" in records[0] and "retrying, at most a minute apart" in records[0]
main.state.sensor_warn_at = main.time.monotonic() - 301; main.report_sensor_open_failure(e121)
assert len([r for r in records if "Cannot open sensor" in r]) == 2
print("hint + throttle OK")
# address and bus come from the environment (hex or decimal)
import os
os.environ["I2C_ADDRESS"] = "0x49"; os.environ["I2C_BUS"] = "0"
importlib.reload(main); assert (main.DEVICE_ADDRESS, main.I2C_BUS_NUM) == (0x49, 0)
os.environ["I2C_ADDRESS"] = "73"; importlib.reload(main); assert main.DEVICE_ADDRESS == 73
del os.environ["I2C_ADDRESS"]; del os.environ["I2C_BUS"]; importlib.reload(main); assert (main.DEVICE_ADDRESS, main.I2C_BUS_NUM) == (0x48, 1)
print("I2C settings from environment OK")
# ---- each station's own sensor distance reaches the 311 report (None when the column is empty or missing)
import tempfile, pathlib   # the earlier reload of `main` reset its database path and clients, so set them up again
main.DB_PATH = pathlib.Path(tempfile.mkdtemp()) / 'd.db'; main.init_db(); db = station_db(); main.sb = db; main.CLOUD_ENABLED = True; main.state.station_id = 'meter-01'; main.MAX_311_REPORTS_PER_DAY = 0   # the reload reset it to the default (1 a day)
for extra, want in (({"sensor_distance_ft": 45.0}, 45.0), ({"sensor_distance_ft": None}, None), ({}, None)):
    STATION_EXTRA.clear(); STATION_EXTRA.update(extra); set_station(db); got.clear(); main.get_station_metadata("meter-01", force=True)
    with sqlite3.connect(main.DB_PATH) as c: c.execute("INSERT INTO exceedances (timestamp,peak_dba,peak_dbc,synced,is_siren,event_class) VALUES (?,?,?,0,0,'A')", (main.iso_utc(main.utc_now()), 90.0, 95.0))
    main.submit_daily_summary_report = lambda **kw: (got.update(kw) or (True, "ok"))
    rid = 50 + len(db.reports); db.add_report(rid); main._process_report({"id": rid}, "meter-01")
    assert got["distance_ft"] == want, (extra, got.get("distance_ft"))
print("station distance reaches the 311 report OK")
print("ALL OK")
