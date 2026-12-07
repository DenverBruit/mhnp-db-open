import sys, types, time, importlib
import numpy as np

# ---- stubs: sounddevice + tflite interpreter ----
class FakeStream:
    opens = 0
    def __init__(s, **kw): s.kw=kw; s.active=False; FakeStream.opens += 1
    def start(s): s.active=True
    def stop(s): s.active=False
    def close(s): pass
sd = types.ModuleType("sounddevice")
sd.InputStream = FakeStream
sd.query_devices = lambda dev, kind: {"default_samplerate": 48000.0}
sys.modules["sounddevice"] = sd

class FakeInterp:
    calls = []
    scores = {}
    def __init__(s, model_path=None, num_threads=None): s.t={}
    def allocate_tensors(s): pass
    def get_input_details(s): return [{"index":0,"shape":np.array([15600])}]
    def get_output_details(s):  # scores deliberately NOT first
        return [{"index":11,"shape":np.array([1,1024])},{"index":12,"shape":np.array([96,64])},{"index":10,"shape":np.array([1,521])}]
    def set_tensor(s,i,x): s.t[i]=x
    def invoke(s):
        x=s.t[0]; FakeInterp.calls.append(x.shape)
        sc=np.zeros((1,521),np.float32)
        rms=float(np.sqrt(np.mean(x**2)))
        for k, v in FakeInterp.scores.items(): sc[0, k] = v
        s.t[10]=sc; s.t[11]=np.zeros((1,1024),np.float32)
    def get_tensor(s,i): return s.t[i]
    def resize_tensor_input(s,*a): pass
m = types.ModuleType("ai_edge_litert"); mi = types.ModuleType("ai_edge_litert.interpreter"); mi.Interpreter=FakeInterp
m.interpreter=mi; sys.modules["ai_edge_litert"]=m; sys.modules["ai_edge_litert.interpreter"]=mi

import siren_detector as sdm
d = sdm.SirenDetector(model_path="/MHNP/tmp/s/yamnet.tflite", vehicle_corridor=False)   # these tests are the model-only rules; the corridor default is in test_corridor.py
assert d.model_loaded and d.frame_len==15600 and d.hw_sample_rate==48000
assert d._scores_index==10, d._scores_index   # picked the 521-wide output despite order
print("output selection OK, rate", d.hw_sample_rate)

# not enough audio yet -> None / False
assert d.classify() is None and d.is_siren() is False

def feed(seconds, amp, rate=48000, freq=1000):
    n=int(seconds*rate); t=np.arange(n)/rate
    x=(amp*np.sin(2*np.pi*freq*t)).astype(np.float32)
    for i in range(0,n,2048):
        c=x[i:i+2048]; d._audio_callback(c.reshape(-1,1),len(c),None,None)


import json
def scenario(scores, **kw):
    FakeInterp.scores = scores
    d.audio_chunks.clear(); feed(4.0, 0.5)
    d.group_min_score = kw.get("min", 0.10)
    return d.classify()

cases = [
  ("motorcycle",  {320: 0.41, 301: 0.20, 294: 0.30}, "motorcycle"),
  ("car",         {301: 0.25, 294: 0.22, 300: 0.13}, "car"),
  ("car passing", {308: 0.30, 294: 0.10},            "car"),
  ("truck",       {310: 0.35, 294: 0.20},            "truck_bus"),
  ("bus",         {315: 0.28},                       "truck_bus"),
  ("music",       {132: 0.55, 163: 0.30, 337: 0.12}, "music"),
  ("bass drum",   {163: 0.40},                       "music"),
  ("train",       {323: 0.45, 322: 0.30},            "rail_air"),
  ("aircraft",    {329: 0.50},                       "rail_air"),
  ("generic",     {294: 0.222, 301: 0.05, 300: 0.126}, "car"),       # like the log on the Pi: vehicle/car scores but car is low
  ("engine only", {337: 0.30, 347: 0.20},            "car"),
  ("unclear",     {467: 0.083, 503: 0.07},           "unclear"),
  ("siren",       {317: 0.90, 320: 0.50},            "siren"),
]
for name, scores, want in cases:
    r = scenario(scores)
    assert r["audio_group"] == want, (name, r["audio_group"], want, r["labels"]["scores"])
    json.dumps(r["labels"])                                   # must be JSON-serializable for the database
    assert r["labels"]["v"] == 4 and r["labels"]["basis"] == "model" and r["labels"]["model"] == "yamnet" and len(r["labels"]["top"]) == 5 and set(r["labels"]["scores"]) >= {"motorcycle", "car", "truck_bus", "music", "rail_air", "vehicle", "siren", "impulse"}
    assert r["is_siren"] == (want == "siren")
print("group cases OK:", len(cases))

# the specific source wins over the generic 'vehicle' score, even when the generic score is higher
r = scenario({320: 0.12, 294: 0.60}); assert r["audio_group"] == "motorcycle"
# below the minimum, a specific group is not named
r = scenario({320: 0.08, 294: 0.05}); assert r["audio_group"] == "unclear"
r = scenario({320: 0.08, 294: 0.30}); assert r["audio_group"] == "car" and r["labels"]["basis"] == "model", "a vehicle of unclear type is a car"
# the threshold is adjustable
r = scenario({320: 0.15}, min=0.20); assert r["audio_group"] == "unclear"
r = scenario({320: 0.15}, min=0.10); assert r["audio_group"] == "motorcycle"
# a siren beats every other group
r = scenario({317: 0.25, 320: 0.90}); assert r["audio_group"] == "siren" and r["labels"]["scores"]["siren"] == 0.25
# is_siren() still works for older callers
FakeInterp.scores = {317: 0.9}; d.audio_chunks.clear(); feed(4.0, 0.5); assert d.is_siren() is True
FakeInterp.scores = {320: 0.9}; d.audio_chunks.clear(); feed(4.0, 0.5); assert d.is_siren() is False
print("group priority + threshold OK")
print("ALL OK")
