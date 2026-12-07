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
    sequence = None
    n = 0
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
        src = ((FakeInterp.sequence[FakeInterp.n] if FakeInterp.n < len(FakeInterp.sequence) else {}) if FakeInterp.sequence else FakeInterp.scores)   # frames past the list (the earlier seconds the siren check also looks at) are silent
        FakeInterp.n += 1
        for k, v in src.items(): sc[0, k] = v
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

import json, random
def run_seq(sequence=None, scores=None, **kw):
    FakeInterp.sequence = sequence; FakeInterp.scores = scores or {}; FakeInterp.n = 0
    d.audio_chunks.clear(); feed(4.0, 0.5)
    for k, v in kw.items(): setattr(d, k, v)
    return d.classify()
def reset(): d.group_min_score, d.vehicle_min_score, d.other_min_score = 0.05, 0.10, 0.15
reset()
assert (d.group_min_score, d.vehicle_min_score, d.other_min_score) == (0.05, 0.10, 0.15), "new defaults"

# --- the same steady scenarios as before, under the new rule
cases = [("motorcycle", {320: 0.41, 301: 0.20, 294: 0.30}, "motorcycle"), ("car", {301: 0.25, 294: 0.22, 300: 0.13}, "car"), ("car passing", {308: 0.30, 294: 0.10}, "car"),
         ("truck", {310: 0.35, 294: 0.20}, "truck_bus"), ("bus", {315: 0.28}, "truck_bus"), ("music", {132: 0.55, 163: 0.30, 337: 0.12}, "music"), ("bass drum", {163: 0.40}, "music"),
         ("train", {323: 0.45, 322: 0.30}, "rail_air"), ("aircraft", {329: 0.50}, "rail_air"), ("engine only: a vehicle of unclear type counts as a car", {337: 0.30, 347: 0.20}, "car"),
         ("unclear", {467: 0.083, 503: 0.07}, "unclear"), ("siren", {317: 0.90, 320: 0.50}, "siren"),
         # what used to be 'vehicle' because the type score was under 0.10 is now a type, and a vehicle of unclear type is a car
         ("weak car (the Pi's log: vehicle .22, car .06)", {294: 0.222, 301: 0.06, 300: 0.126}, "car"), ("weak motorcycle", {320: 0.06, 301: 0.04, 294: 0.5}, "motorcycle"),
         ("weak truck", {310: 0.055, 294: 0.3}, "truck_bus")]
for name, scores, want in cases:
    r = run_seq(scores=scores); assert r["audio_group"] == want, (name, r["audio_group"], want, r["labels"]["peak"])
    json.dumps(r["labels"]); assert r["labels"]["v"] == 4 and r["labels"]["basis"] == "model" and set(r["labels"]["peak"]) == {"motorcycle", "car", "truck_bus", "music", "rail_air", "vehicle", "not_vehicle"} and set(r["labels"]["scores"]) >= {"siren", "impulse"}
print("steady scenarios OK:", len(cases))

# --- below the new minimum a type is still not named
assert run_seq(scores={301: 0.04, 294: 0.5})["audio_group"] == "car", "generic vehicle evidence with no clear type is a car"
assert run_seq(scores={301: 0.03, 294: 0.05})["audio_group"] == "unclear"
assert run_seq(scores={320: 0.04, 301: 0.045, 294: 0.12})["audio_group"] == "car"
# --- music and trains are held to a higher bar, and must beat the best vehicle type
assert run_seq(scores={132: 0.12})["audio_group"] == "unclear", "weak music is not enough to take an event out of the vehicle count"
assert run_seq(scores={132: 0.20, 301: 0.30})["audio_group"] == "car"; assert run_seq(scores={132: 0.40, 301: 0.20})["audio_group"] == "music"
assert run_seq(scores={323: 0.16, 294: 0.4})["audio_group"] == "rail_air"; assert run_seq(scores={323: 0.16, 301: 0.2})["audio_group"] == "car"
print("minimums + non-vehicle sources OK")

# --- a brief pass-by: judged on the loudest frames, not diluted by the 3 s average
blip = [{}, {}, {}, {320: 0.05, 294: 0.2}, {320: 0.40, 294: 0.3}]            # a motorcycle only in the last frames
r = run_seq(sequence=blip)
assert r["audio_group"] == "motorcycle" and r["labels"]["peak"]["motorcycle"] == 0.4 and abs(r["labels"]["scores"]["motorcycle"] - 0.09) < 0.002, r["labels"]
old_rule = sdm.pick_audio_group({**r["labels"]["scores"], "music": 0, "rail_air": 0}, 0.10, 0.10, 0.15)[0]
assert old_rule != "motorcycle", "the old window average (0.09) and 0.10 minimum would have missed it: " + old_rule
# sound from before the event does not leak in: only the last EVENT_FRAMES frames count
r = run_seq(sequence=[{320: 0.6}, {320: 0.5}, {}, {}, {}]); assert r["audio_group"] == "unclear" and r["labels"]["peak"]["motorcycle"] == 0.0 and r["labels"]["scores"]["motorcycle"] > 0.2
r = run_seq(sequence=[{}, {}, {}, {320: 0.3}, {}]); assert r["audio_group"] == "motorcycle", "the second-to-last frame counts too"
# top classes describe the event frames
r = run_seq(sequence=[{301: 0.9}, {301: 0.9}, {301: 0.9}, {}, {320: 0.4}]); assert r["labels"]["top"][0][0] == "Motorcycle" and r["labels"]["top"][0][1] == 0.4, r["labels"]["top"]
# sirens are still judged on the whole window: one loud blip is not a siren, a sustained tone is
assert run_seq(sequence=[{}, {}, {}, {}, {317: 0.9}])["is_siren"] is False
r = run_seq(sequence=[{317: 0.9}] * 4 + [{}]); assert r["is_siren"] is True and r["audio_group"] == "siren"
print("pass-by (peak frames) OK")

# --- adjustable, and the old behaviour is one setting away
r = run_seq(scores={320: 0.06, 294: 0.5}, group_min_score=0.10); assert r["audio_group"] == "car"; reset()   # no clear type, so the generic evidence makes it a car
r = run_seq(scores={320: 0.06, 294: 0.5}, group_min_score=0.02); assert r["audio_group"] == "motorcycle"; reset()
r = run_seq(scores={132: 0.2}, other_min_score=0.30); assert r["audio_group"] == "unclear"; reset()
# is_siren() for older callers
FakeInterp.sequence = None; FakeInterp.scores = {317: 0.9}; FakeInterp.n = 0; d.audio_chunks.clear(); feed(4.0, 0.5); assert d.is_siren() is True
FakeInterp.scores = {320: 0.9}; d.audio_chunks.clear(); feed(4.0, 0.5); assert d.is_siren() is False

# --- the module-level rule, directly, for the SQL to mirror: random scores, every branch
random.seed(3); seen = set()
for _ in range(4000):
    g = {k: random.choice([0, 0, 0.02, 0.04, 0.05, 0.06, 0.09, 0.1, 0.14, 0.15, 0.2, 0.5]) for k in ("motorcycle", "car", "truck_bus", "music", "rail_air", "vehicle")}
    seen.add(sdm.pick_audio_group(g)[0])   # (group, basis)
assert seen == {"motorcycle", "car", "truck_bus", "music", "rail_air", "unclear"}, seen
assert "vehicle" not in seen and "vehicle" not in sdm.AUDIO_GROUPS, "the monitor never labels an event just 'vehicle' any more"
print("ALL OK")
