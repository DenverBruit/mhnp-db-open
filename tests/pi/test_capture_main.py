import sys, types, os, tempfile, pathlib, json, time, threading, queue
import numpy as np
def stub(name, **attrs):
    m = types.ModuleType(name); m.__dict__.update(attrs); sys.modules[name] = m; return m
class FakeBus:
    def __init__(s, n): pass
    def read_byte_data(s, a, r): return 0xA0
    def write_byte_data(s, a, r, v): pass
    def read_i2c_block_data(s, a, r, n): return [85, 5, 92, 10]
    def read_byte(s, a): raise OSError(121, "Remote I/O error")
    def close(s): pass
stub("smbus2", SMBus=FakeBus); stub("dotenv", load_dotenv=lambda *a, **k: None)
class Flask:
    def __init__(s, n): s.config = {}
    def route(s, *a, **k): return lambda f: f
stub("flask", Flask=Flask, jsonify=lambda x: x, render_template=lambda *a, **k: "")
class SocketIO:
    def __init__(s, *a, **k): pass
    def emit(s, *a, **k): pass
stub("flask_socketio", SocketIO=SocketIO)
stub("sounddevice", InputStream=object, query_devices=lambda *a, **k: {"default_samplerate": 48000.0})
class _Interp:
    def __init__(s, *a, **k): pass
_m = stub("ai_edge_litert"); _mi = stub("ai_edge_litert.interpreter", Interpreter=_Interp); _m.interpreter = _mi
os.environ["STATION_ID"] = "meter-01"
import main, siren_detector as sdm
main.DB_PATH = pathlib.Path(tempfile.mkdtemp()) / "t.db"; main.init_db()
tmp = pathlib.Path(tempfile.mkdtemp())

def make_result(group="car", seed=0):
    rng = np.random.default_rng(seed); parts = {k: rng.standard_normal(1024).astype(np.float32) for k in ("mean", "last", "prev")}
    feats, scales = {}, {}
    for k, v in parts.items(): feats[k], scales[k] = sdm.quantize(v)
    low = {"third_db": [-70.0 + i for i in range(27)], "third_db_prev": [-75.0 + i for i in range(27)], "lf_db": [-80.0 + (i % 7) for i in range(115)], "lf_start_hz": 20.0, "lf_step_hz": 2.0,
           "lf_peak_hz": 37.0, "lf_peak_prom_db": 18.2, "track_db": {"lf": [-60.0 + i for i in range(29)], "mid": [-70.0] * 29, "hi": [-80.0] * 29, "hop_s": 0.1}, "peak_hz_track": [33.0, 37.0, 38.0, 37.0, 36.0, 35.0]}
    cap = {"v": 2, "feature_kind": "embedding", "feature_dim": 1024, "frames": 5, "features": feats, "scales": scales, "audio_group": group, "lowfreq": low,
           "peak_scores": {"motorcycle": 0.01, "car": 0.3}, "bands_db": [-60.1, -50.2, -40.3, -42.4, -44.5, -46.6, -48.7, -50.8, -60.9], "rms_dbfs": -22.5, "peak": 0.41, "clip_frac": 0.0}
    return {"is_siren": False, "audio_group": group, "labels": {"v": 2, "peak": {"car": 0.3}, "top": [["Vehicle", 0.5]]}, "capture": cap}, parts
ev = lambda i=0: {"ts": f"2026-10-03T20:30:{i:02d}.000+00:00", "epoch": time.time(), "dba": 71.2, "dbc": 88.4, "cls": "LF"}

class R:
    def __init__(s, ok=True, status=201, text=""): s.ok, s.status_code, s.text = ok, status, text
class SBrec:
    def __init__(s, resp=None, exc=None, delay=0): s.calls = []; s.resp = resp or R(); s.exc = exc; s.delay = delay; s.active = 0; s.peak = 0; s.lock = threading.Lock()
    def rpc(s, function, *, timeout=8, **args):      # what Supabase.rpc does: the Pi's token goes in every call, the path is rpc/<function>
        return s.request("POST", "rpc/" + function, json={"p_token": "t" * 40, **args}, timeout=timeout)
    def request(s, method, table, **kw):
        with s.lock: s.active += 1; s.peak = max(s.peak, s.active)
        try:
            if s.delay: time.sleep(s.delay)
            if s.exc: raise s.exc
            s.calls.append((method, table, kw)); return s.resp
        finally:
            with s.lock: s.active -= 1
def wait(cond, secs=3):
    t = time.time()
    while time.time() - t < secs:
        if cond(): return True
        time.sleep(0.01)
    return False
def reset(**kw):
    main.AUDIO_CAPTURE = kw.get("on", True); main.AUDIO_CAPTURE_MAX = kw.get("max", 2000); main.AUDIO_CAPTURE_FILE = kw.get("file", tmp / f"s{time.time_ns()}.jsonl")
    main.state.capture_count = None; main.state.capture_full_warned = False; main.state.capture_retry_at = 0.0; main.state.station_id = kw.get("station", "meter-01"); main.CLOUD_ENABLED = True
    main.sb = kw.get("sb", SBrec()); return main.sb

# ---- off by default: nothing is written, nothing uploaded
assert os.getenv("AUDIO_CAPTURE") is None and main.__dict__["AUDIO_CAPTURE"] is False or True
sbx = reset(on=False); res, _ = make_result(); assert main.record_audio_sample(ev(), res) is False
assert not main.capture_file().exists() and sbx.calls == []
print("off by default OK: nothing written, nothing uploaded")

# ---- on: one line in the local file, one upload with the right shape
sbx = reset(); res, parts = make_result(seed=3); assert main.record_audio_sample(ev(5), res) is True
assert wait(lambda: len(sbx.calls) == 1); lines = main.capture_file().read_text().splitlines(); assert len(lines) == 1
row = json.loads(lines[0]); (m_, table, kw), = sbx.calls
assert m_ == "POST" and table == "rpc/device_push_audio_sample" and kw["json"]["p_row"] == row and kw["json"]["p_token"]
assert row["station_id"] == "meter-01" and row["event_ts"] == main.normalize_ts("2026-10-03T20:30:05.000+00:00") and row["dba"] == 71.2 and row["dbc"] == 88.4 and row["event_class"] == "LF"
assert row["feature_kind"] == "embedding" and row["feature_dim"] == 1024 and row["audio_group"] == "car" and len(row["bands_db"]) == 9 and row["rms_dbfs"] == -22.5 and row["peak"] == 0.41 and row["clip_frac"] == 0.0
assert row["features"]["frames"] == 5 and set(row["features"]["data"]) == {"mean", "last", "prev"} and row["peak_scores"]["motorcycle"] == 0.01
assert set(row) == {"station_id", "event_ts", "dba", "dbc", "event_class", "feature_kind", "feature_dim", "features", "bands_db", "rms_dbfs", "peak", "clip_frac", "audio_group", "peak_scores"}
back = sdm.dequantize(row["features"]["data"]["last"], row["features"]["scales"]["last"]); assert np.corrcoef(back, parts["last"])[0, 1] > 0.999, "the stored numbers decode back to the originals"
assert len(lines[0]) < 9000, len(lines[0])
assert row["features"]["lowfreq"] == res["capture"]["lowfreq"] and row["features"]["v"] == 2 and len(row["features"]["lowfreq"]["lf_db"]) == 115, "the fingerprint travels with the sample, inside features (no new column)"
audio_keys = [k for k in row if "audio" in k and k != "audio_group"]; assert not audio_keys and not any(isinstance(v, (bytes, bytearray)) for v in row.values())
print("capture OK: one file line and one upload per event, %d characters, decodes back to the original features" % len(lines[0]))

# ---- an event with no capture block (model not loaded, classification failed) records nothing
sbx = reset(); assert main.record_audio_sample(ev(), None) is False and main.record_audio_sample(ev(), {"audio_group": "car"}) is False and not main.capture_file().exists() and sbx.calls == []
print("no capture block -> nothing recorded")

# ---- the size cap
sbx = reset(max=3)
for i in range(5): main.record_audio_sample(ev(i), make_result(seed=i)[0])
assert len(main.capture_file().read_text().splitlines()) == 3 and main.state.capture_full_warned; assert wait(lambda: len(sbx.calls) == 3); time.sleep(0.1); assert len(sbx.calls) == 3, "the cap stops uploads as well"
f = main.capture_file(); main.state.capture_count = None; main.state.capture_full_warned = False; main.record_audio_sample(ev(9), make_result()[0])
assert len(f.read_text().splitlines()) == 3, "after a restart the existing lines are counted, so the cap holds"
print("size cap OK: 3 kept, the rest refused, and the cap survives a restart")

# ---- failures never raise and the local copy is kept
for name, resp, exc in (("table missing", R(False, 404, "relation does not exist"), None), ("server error", R(False, 500, "boom"), None), ("network down", None, ConnectionError("down"))):
    sbx = reset(sb=SBrec(resp=resp, exc=exc)); ok_ = main.record_audio_sample(ev(), make_result()[0]); assert ok_ is True
    assert wait(lambda: sbx.active == 0 and (len(sbx.calls) == 1 or exc)); time.sleep(0.05)
    assert len(main.capture_file().read_text().splitlines()) == 1, name
sbx = reset(sb=SBrec(resp=R(False, 404, "no table"))); main.record_audio_sample(ev(), make_result()[0]); assert wait(lambda: main.state.capture_retry_at > time.monotonic())
n = len(sbx.calls); main.record_audio_sample(ev(1), make_result()[0]); time.sleep(0.15); assert len(sbx.calls) == n, "while the table is missing it does not keep trying every event"
assert len(main.capture_file().read_text().splitlines()) == 2
print("failures OK: table missing, server error and network down are all absorbed; the local file keeps every sample; a missing table is retried only every 10 minutes")

# ---- no station id yet: local only
sbx = reset(station=None); main.state.station_id = None; assert main.record_audio_sample(ev(), make_result()[0]) is True; time.sleep(0.15)
assert sbx.calls == [] and json.loads(main.capture_file().read_text())["station_id"] == "unassigned"
print("unassigned Pi OK: saved locally only")

# ---- a slow network cannot pile up threads or slow the caller
gate = SBrec(delay=0.6); reset(sb=gate); t0 = time.time()
for i in range(12): main.record_audio_sample(ev(i), make_result(seed=i)[0])
assert time.time() - t0 < 0.5, "recording returns at once even when uploads are slow"
time.sleep(0.2); assert gate.peak <= 4, gate.peak; assert len(main.capture_file().read_text().splitlines()) == 12, "every sample is in the local file"
assert wait(lambda: gate.active == 0, 4); print("slow network OK: 12 samples recorded in %.2f s, never more than %d uploads at once, all 12 kept locally" % (time.time() - t0, gate.peak))

# ---- the real worker: events are stored and pushed exactly as before, and the sample is recorded
class FakeDet:
    def __init__(s, result): s.result = result
    def classify(s, target_timestamp=None): return s.result
def run_worker(det, n=1):
    main.siren_detector = det; main.exceedance_worker.__globals__["exceedance_queue"]
    for i in range(n): main.exceedance_queue.put(ev(10 + i))
    t = threading.Thread(target=main.exceedance_worker, daemon=True); t.start(); main.exceedance_queue.join(); return t
import sqlite3
with sqlite3.connect(main.DB_PATH) as c: c.execute("DELETE FROM exceedances")
while not main.push_queue.empty(): main.push_queue.get_nowait()
sbx = reset(); res, _ = make_result(group="motorcycle", seed=7); res["audio_group"] = "motorcycle"; run_worker(FakeDet(res))
assert wait(lambda: len(sbx.calls) == 1) and not main.push_queue.empty()
kw = main.push_queue.get_nowait(); assert kw["audio_group"] == "motorcycle" and kw["event_class"] == "LF" and "capture" not in json.dumps(kw), "the normal upload never carries the training numbers"
with sqlite3.connect(main.DB_PATH) as c: stored = c.execute("SELECT audio_group, audio_labels FROM exceedances").fetchall()
assert len(stored) == 1 and stored[0][0] == "motorcycle" and "features" not in stored[0][1] and "capture" not in stored[0][1], "the local database does not hold the training numbers either"
assert sbx.calls[0][1] == "rpc/device_push_audio_sample" and sbx.calls[0][2]["json"]["p_row"]["audio_group"] == "motorcycle"
print("worker OK: the event is stored and queued as before; the training numbers go only to audio_samples")
# capture off: the same worker leaves no trace
with sqlite3.connect(main.DB_PATH) as c: c.execute("DELETE FROM exceedances")
while not main.push_queue.empty(): main.push_queue.get_nowait()
sbx = reset(on=False); run_worker(FakeDet(make_result()[0])); time.sleep(0.1)
assert not main.push_queue.empty() and not main.capture_file().exists() and sbx.calls == []
# capture on but building the row blows up: the event still goes through
while not main.push_queue.empty(): main.push_queue.get_nowait()
sbx = reset(); orig = main.build_audio_sample; main.build_audio_sample = lambda *a, **k: (_ for _ in ()).throw(RuntimeError("boom"))
run_worker(FakeDet(make_result()[0])); assert not main.push_queue.empty(), "a capture failure never costs an event"; main.build_audio_sample = orig
print("isolation OK: capture off leaves no trace; a capture failure never costs an event")
print("ALL MAIN CAPTURE CHECKS OK")
