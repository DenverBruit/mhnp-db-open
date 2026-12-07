"""Tests for the vehicle-corridor rule in siren_detector.py (labels v3). Run from the folder holding siren_detector.py:
    python test_corridor.py
Uses fake sounddevice / TFLite modules, so it runs on a PC with only numpy installed."""
import json, os, sys, types
import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

class FakeStream:
    def __init__(s, **kw): s.active = False
    def start(s): s.active = True
    def stop(s): s.active = False
    def close(s): pass
sd = types.ModuleType("sounddevice"); sd.InputStream = FakeStream
sd.query_devices = lambda dev, kind: {"default_samplerate": 48000.0}
sys.modules["sounddevice"] = sd

class FakeInterp:
    scores = {}
    def __init__(s, model_path=None, num_threads=None): s.t = {}
    def allocate_tensors(s): pass
    def get_input_details(s): return [{"index": 0, "shape": np.array([15600])}]
    def get_output_details(s): return [{"index": 10, "shape": np.array([1, 521])}]
    def set_tensor(s, i, x): s.t[i] = x
    def invoke(s):
        sc = np.zeros((1, 521), np.float32)
        for k, v in FakeInterp.scores.items(): sc[0, k] = v
        s.t[10] = sc
    def get_tensor(s, i): return s.t[i]
    def resize_tensor_input(s, *a): pass
m = types.ModuleType("ai_edge_litert"); mi = types.ModuleType("ai_edge_litert.interpreter")
mi.Interpreter = FakeInterp; m.interpreter = mi
sys.modules["ai_edge_litert"] = m; sys.modules["ai_edge_litert.interpreter"] = mi

import siren_detector as sdm

def run(det, scores):
    FakeInterp.scores = scores
    det.audio_chunks.clear()
    x = (0.5 * np.sin(2 * np.pi * 1000 * np.arange(4 * 48000) / 48000)).astype(np.float32)
    for i in range(0, len(x), 2048):
        c = x[i:i + 2048]; det._audio_callback(c.reshape(-1, 1), len(c), None, None)
    r = det.classify()
    json.dumps(r["labels"])
    return r["audio_group"], r["labels"]["basis"]

os.environ.pop("VEHICLE_CORRIDOR", None)
on = sdm.SirenDetector(model_path="yamnet.tflite")
assert on.vehicle_corridor is True, "corridor mode should be on by default"
off = sdm.SirenDetector(model_path="yamnet.tflite", vehicle_corridor=False)
os.environ["VEHICLE_CORRIDOR"] = "0"
assert sdm.SirenDetector(model_path="yamnet.tflite").vehicle_corridor is False, "VEHICLE_CORRIDOR=0 turns it off"
os.environ.pop("VEHICLE_CORRIDOR")

cases = [  # (name, scores, corridor ON result, corridor OFF result)
    ("motorcycle",        {320: 0.41},                       ("motorcycle", "model"), ("motorcycle", "model")),
    ("car",               {301: 0.25},                       ("car", "model"),        ("car", "model")),
    ("truck",             {310: 0.35},                       ("truck_bus", "model"),  ("truck_bus", "model")),
    ("engine only",       {337: 0.30},                       ("car", "model"),        ("car", "model")),
    ("rumble (new class)",{487: 0.20},                       ("car", "model"),        ("car", "model")),
    ("tire squeal (new)", {307: 0.15},                       ("car", "model"),        ("car", "model")),
    ("music",             {132: 0.55},                       ("music", "model"),      ("music", "model")),
    ("train",             {323: 0.45},                       ("rail_air", "model"),   ("rail_air", "model")),
    ("siren",             {317: 0.90, 320: 0.5},             ("siren", "model"),      ("siren", "model")),
    ("ambient only",      {503: 0.40, 508: 0.20},            ("car", "site"),         ("unclear", "model")),
    ("nothing at all",    {},                                ("car", "site"),         ("unclear", "model")),
    ("boom / pop",        {430: 0.35, 428: 0.20},            ("car", "site"),         ("unclear", "model")),
    ("weak vehicle",      {294: 0.06, 503: 0.3},             ("car", "site"),         ("unclear", "model")),
    ("shouting",          {6: 0.60, 0: 0.40},                ("unclear", "model"),    ("unclear", "model")),
    ("dog barking",       {70: 0.45},                        ("unclear", "model"),    ("unclear", "model")),
    ("thunder",           {281: 0.50},                       ("unclear", "model"),    ("unclear", "model")),
    ("weak speech",       {0: 0.20},                         ("car", "site"),         ("unclear", "model")),   # below 0.30
    ("speech beats weak vehicle", {0: 0.32, 294: 0.08},      ("unclear", "model"),    ("unclear", "model")),
    ("vehicle beats speech",      {0: 0.32, 294: 0.35},      ("car", "model"),        ("car", "model")),
]

for name, scores, want_on, want_off in cases:
    got_on, got_off = run(on, scores), run(off, scores)
    assert got_on == want_on, (name, "corridor on", got_on, want_on)
    assert got_off == want_off, (name, "corridor off", got_off, want_off)
print("corridor cases OK:", len(cases))

r = on.last_result
assert r["labels"]["v"] >= 3 and "not_vehicle" in r["labels"]["peak"]
print("ALL OK")
