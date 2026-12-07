import sys, types, math, json, importlib
import numpy as np
sys.path.insert(0, "/MHNP/tmp/s")

class FakeStream:
    def __init__(s, **kw): s.kw = kw; s.active = False
    def start(s): s.active = True
    def stop(s): s.active = False
    def close(s): pass
sd = types.ModuleType("sounddevice"); sd.InputStream = FakeStream; sd.query_devices = lambda dev, kind: {"default_samplerate": 48000.0}
sys.modules["sounddevice"] = sd

class FakeInterp:
    layout = "full"            # 'full': scores, embeddings, spectrogram (scores not first) | 'scores_only'
    scores = {}
    emb_value = 0.0
    def __init__(s, model_path=None, num_threads=None): s.t = {}
    def allocate_tensors(s): pass
    def get_input_details(s): return [{"index": 0, "shape": np.array([15600])}]
    def get_output_details(s):
        if FakeInterp.layout == "scores_only": return [{"index": 10, "shape": np.array([1, 521])}]
        return [{"index": 11, "shape": np.array([1, 1024])}, {"index": 12, "shape": np.array([96, 64])}, {"index": 10, "shape": np.array([1, 521])}]
    def set_tensor(s, i, x): s.t[i] = x
    def invoke(s):
        x = s.t[0]; sc = np.zeros((1, 521), np.float32)
        for k, v in FakeInterp.scores.items(): sc[0, k] = v
        s.t[10] = sc
        rng = np.random.default_rng(int(abs(float(x.sum())) * 1000) % (2 ** 32))     # an embedding that depends on the sound
        s.t[11] = (rng.standard_normal((1, 1024)) * 0.3 + FakeInterp.emb_value).astype(np.float32)
    def get_tensor(s, i): return s.t[i]
    def resize_tensor_input(s, *a): pass
m = types.ModuleType("ai_edge_litert"); mi = types.ModuleType("ai_edge_litert.interpreter"); mi.Interpreter = FakeInterp
m.interpreter = mi; sys.modules["ai_edge_litert"] = m; sys.modules["ai_edge_litert.interpreter"] = mi
import siren_detector as sdm

def make(**kw):
    d = sdm.SirenDetector(model_path="/MHNP/tmp/s/yamnet.tflite", **kw)
    return d
def feed(d, seconds, amp, freq=1000, rate=48000, clip=False):
    n = int(seconds * rate); t = np.arange(n) / rate; x = (amp * np.sin(2 * np.pi * freq * t)).astype(np.float32)
    if clip: x = np.clip(x * 5, -1, 1)
    d.audio_chunks.clear()
    for i in range(0, n, 2048):
        c = x[i:i + 2048]; d._audio_callback(c.reshape(-1, 1), len(c), None, None)

# ---- helpers
rng = np.random.default_rng(1); v = (rng.standard_normal(1024) * 0.7).astype(np.float32)
txt, scale = sdm.quantize(v); back = sdm.dequantize(txt, scale)
assert len(txt) == 1368 and abs(scale - float(np.abs(v).max())) < 1e-6
assert float(np.max(np.abs(back - v))) <= scale / 127 / 2 + 1e-6, "8-bit packing is accurate to half a step"
assert np.corrcoef(v, back)[0, 1] > 0.999
z, zs = sdm.quantize(np.zeros(10)); assert np.all(sdm.dequantize(z, zs) == 0), "an all-zero vector survives"
print("packing OK: 1024 numbers -> 1368 characters, error under half a step")

def tone(freq, amp, rate=16000, seconds=1.0, clip=False):
    t = np.arange(int(rate * seconds)) / rate; x = (amp * np.sin(2 * np.pi * freq * t)).astype(np.float32)
    return np.clip(x * 8, -1, 1) if clip else x
bands = lambda f, a=0.2: sdm.sound_summary(tone(f, a))["bands_db"]
edges = sdm.BAND_EDGES_HZ
for f in (50, 120, 250, 500, 1000, 2000, 4000, 7000):
    b = bands(f); k = int(np.argmax(b)); assert edges[k] <= f < edges[k + 1], (f, k, b)
    others = sorted(b)[:-1]; assert b[k] - max(others) > 25, (f, b)
print("octave bands OK: each test tone lands in its own band, at least 25 dB above every other band")
q = sdm.sound_summary(tone(1000, 0.1)); lo = sdm.sound_summary(tone(1000, 0.01))
assert abs((q["rms_dbfs"] - lo["rms_dbfs"]) - 20) < 0.5 and abs(q["rms_dbfs"] - (20 * math.log10(0.1 / math.sqrt(2)))) < 0.2 and q["clip_frac"] == 0 and abs(q["peak"] - 0.1) < 0.002
cl = sdm.sound_summary(tone(200, 0.5, clip=True)); assert cl["clip_frac"] > 0.3 and cl["peak"] == 1.0, cl
assert sdm.sound_summary(np.zeros(100)) is None, "too little audio gives nothing, not a wrong number"
print("level and clipping OK: 10x quieter is 20 dB lower; a clipped tone shows %.0f%% clipped samples" % (100 * cl["clip_frac"]))

# ---- default: nothing is captured
d = make(); assert d.capture_features is False
feed(d, 4.0, 0.3); FakeInterp.scores = {301: 0.3, 294: 0.5}; r0 = d.classify()
assert r0 and "capture" not in r0, "capture is off unless asked for"
import os; os.environ["AUDIO_CAPTURE"] = "1"; assert make().capture_features is True; os.environ["AUDIO_CAPTURE"] = "0"; assert make().capture_features is False; del os.environ["AUDIO_CAPTURE"]
print("default off OK; $AUDIO_CAPTURE=1 turns it on")

# ---- on, with an embedding output
FakeInterp.layout = "full"; FakeInterp.emb_value = 0.0
dc = make(capture_features=True); assert dc._embed_index == 11 and dc._scores_index == 10
feed(dc, 4.0, 0.3); FakeInterp.scores = {301: 0.3, 294: 0.5}; r1 = dc.classify()
cap = r1["capture"]
assert cap["v"] == 2 and cap["feature_kind"] == "embedding" and cap["feature_dim"] == 1024 and cap["frames"] >= 3
assert set(cap["features"]) == {"mean", "last", "prev"} and set(cap["scales"]) == {"mean", "last", "prev"}
assert all(len(t) == 1368 for t in cap["features"].values()), "each part is 1024 8-bit numbers"
assert len(cap["bands_db"]) == 9 and cap["audio_group"] == r1["audio_group"] == "car" and cap["peak_scores"] == r1["labels"]["peak"]
assert 0 < cap["peak"] <= 0.31 and cap["clip_frac"] == 0 and -20 < cap["rms_dbfs"] < -10
size = len(json.dumps(cap, separators=(",", ":"))); assert size < 8000, size
last = sdm.dequantize(cap["features"]["last"], cap["scales"]["last"]); mean = sdm.dequantize(cap["features"]["mean"], cap["scales"]["mean"])
assert last.shape == (1024,) and np.abs(last).max() > 0.2 and not np.allclose(last, mean), "the last frame and the mean are different vectors"
print("capture with embeddings OK: %d bytes of JSON, 3 vectors of 1024, 9 bands" % size)
# the real classification is exactly what it was without capture
FakeInterp.scores = {301: 0.3, 294: 0.5}; feed(d, 4.0, 0.3); a = d.classify(); feed(dc, 4.0, 0.3); b = dc.classify()
assert a["audio_group"] == b["audio_group"] and a["labels"] == b["labels"] and a["is_siren"] == b["is_siren"] and a["top"] == b["top"]
print("classification identical with and without capture")

# ---- a model with no embedding output: the 521 scores are used instead
FakeInterp.layout = "scores_only"; ds = make(capture_features=True); assert ds._embed_index is None
feed(ds, 4.0, 0.3); FakeInterp.scores = {320: 0.4, 294: 0.5}; r2 = ds.classify(); c2 = r2["capture"]
assert c2["feature_kind"] == "scores" and c2["feature_dim"] == 521 and r2["audio_group"] == "motorcycle"
assert sdm.dequantize(c2["features"]["last"], c2["scales"]["last"])[320] > 0.39, "the motorcycle score is in the saved vector"
print("capture with only scores OK (521 numbers)")
FakeInterp.layout = "full"

# ---- clipping is reported even though the classifier may normalise the sound
dn = make(capture_features=True, normalize=True); feed(dn, 4.0, 0.9, freq=200, clip=True); FakeInterp.scores = {301: 0.3}
c3 = dn.classify()["capture"]; assert c3["clip_frac"] > 0.2 and abs(c3["peak"] - 1.0) < 0.01, "levels are of the microphone's own audio, before normalising (the resampler overshoots a clipped peak by about 0.1%)"
dq = make(capture_features=True, normalize=True); feed(dq, 4.0, 0.05); c4 = dq.classify()["capture"]; assert c4["peak"] < 0.06 and c4["rms_dbfs"] < -25
print("clipping and level come from the raw microphone audio, not the normalised copy")

# ---- a failure in capture never breaks the classification
orig = dc._make_capture
dc._make_capture = lambda *a, **k: (_ for _ in ()).throw(RuntimeError("boom"))
feed(dc, 4.0, 0.3); FakeInterp.scores = {301: 0.3, 294: 0.5}; r5 = dc.classify()
assert r5 and r5["audio_group"] == "car" and "capture" not in r5
dc._make_capture = orig
print("a capture error is logged and the event is classified as usual")
# ---- snapshot_audio and classify(audio=...): the audio taken at an event's peak is what gets classified later
ds2 = make(capture_features=False); FakeInterp.layout = "full"; FakeInterp.scores = {320: 0.4, 294: 0.5}
feed(ds2, 4.0, 0.3)
snap = ds2.snapshot_audio(); assert snap is not None and snap.dtype == np.float32 and len(snap) >= ds2.frame_len and snap is not ds2.get_aligned_audio_buffer(None)
live_before = ds2.classify(); via_snap = ds2.classify(audio=snap)
assert via_snap["audio_group"] == live_before["audio_group"] == "motorcycle" and via_snap["labels"] == live_before["labels"], "classifying the snapshot equals classifying the live buffer it came from"
# the point of the snapshot: the live buffer moves on, the snapshot does not
feed(ds2, 4.0, 0.0001); FakeInterp.scores = {301: 0.5, 294: 0.2}                     # the microphone now hears something else entirely
later_live = ds2.classify(); later_snap = ds2.classify(audio=snap)
assert later_live["audio_group"] == "car" and later_snap["audio_group"] == "car", "scores come from the model (fake here), so check the audio the model was given instead"
given = []
orig_infer = ds2._infer; ds2._infer = lambda frame, want_embedding=False: (given.append(float(np.abs(frame).max())), orig_infer(frame, want_embedding))[1]
ds2.classify(); live_peak = max(given); given.clear(); ds2.classify(audio=snap); snap_peak = max(given); ds2._infer = orig_infer
assert live_peak < 0.01 < 0.25 < snap_peak, (live_peak, snap_peak)
assert ds2.snapshot_audio() is not None
short = make(); short.audio_chunks.clear(); assert short.snapshot_audio() is None, "no audio yet gives None, not an error"
assert ds2.classify(audio=np.zeros(100, dtype=np.float32)) is None, "a snapshot that is too short is refused"
dn = make(); dn.model_loaded = False; assert dn.snapshot_audio() is None
print("snapshot OK: the snapshot keeps the sound that was playing at the peak while the live buffer moves on; classifying it matches classifying the live buffer; short or missing audio is refused")
# =================================================================== the low-frequency fingerprint
R = 16000
def sine(f, a=0.2, seconds=1.0): t_ = np.arange(int(R * seconds)) / R; return (a * np.sin(2 * np.pi * f * t_)).astype(np.float32)
centers = sdm.THIRD_OCTAVE_CENTERS_HZ; assert len(centers) == 27 and centers[0] == 20 and centers[-1] == 8000
ed = [(fc * 2 ** (-1 / 6), fc * 2 ** (1 / 6)) for fc in centers]
# 1. every third-octave band hears its own tone and little else
for k, fc in enumerate(centers[:-1]):
    f = fc if fc >= 25 else 21.0
    b = sdm.third_octave_db(sine(f, 0.2), R); top = int(np.argmax(b)); assert top == k, (fc, top, b[max(0, k - 2):k + 3])
    far = [v for j, v in enumerate(b) if abs(j - k) >= 3]; assert b[k] - max(far) > 25, (fc, b[k], max(far))
b8 = sdm.third_octave_db(sine(7500, 0.2), R); assert int(np.argmax(b8)) == 26, "a 7.5 kHz tone is in the top band"
print("third-octave bands OK: all 27 bands pick up a tone placed in them, at least 25 dB above bands 3 or more away")
# 2. level scaling and silence
a = sdm.third_octave_db(sine(100, 0.1), R); c = sdm.third_octave_db(sine(100, 0.01), R); k100 = centers.index(100)
assert abs((a[k100] - c[k100]) - 20) < 0.3, (a[k100], c[k100])
z = sdm.third_octave_db(np.zeros(R, np.float32), R); assert all(v == -120.0 for v in z) and all(np.isfinite(v) for v in z), z
rng2 = np.random.default_rng(5); nz = sdm.third_octave_db((rng2.standard_normal(R) * 0.05).astype(np.float32), R)
assert all(np.isfinite(nz)) and nz[-2] > nz[0] + 3, "white noise gets louder per band toward the high end, as third-octave bands widen"
print("levels OK: 10x quieter is 20 dB lower; silence is a finite -120 dB; noise gives finite numbers")
# 3. the narrow low-frequency spectrum finds an engine-like line and ignores noise
nb = sdm.lf_narrowband(sine(37, 0.2), R); assert len(nb["levels"]) == 115 and abs(nb["peak_hz"] - 37) <= 2 and nb["prominence_db"] > 25, nb["peak_hz"]
eng = sum(sine(37 * h, 0.2 / h) for h in (1, 2, 3, 4, 5)); nb2 = sdm.lf_narrowband(eng, R)
assert nb2["peak_hz"] in (36.0, 37.0, 38.0) and nb2["prominence_db"] > 20, nb2["peak_hz"]
for seed in range(5):
    nn = sdm.lf_narrowband((np.random.default_rng(seed).standard_normal(R) * 0.1).astype(np.float32), R); assert nn["prominence_db"] < 16, (seed, nn["prominence_db"])
print("narrow spectrum OK: a 37 Hz engine line is found at %.0f Hz standing %.0f dB above the rest; noise never stands out more than 16 dB" % (nb["peak_hz"], nb["prominence_db"]))
for f in (24, 45, 80, 120, 200, 246):
    assert abs(sdm.lf_narrowband(sine(f), R)["peak_hz"] - f) <= 1.5, f
# 4. level tracks: a pass-by shape in three ranges
rise = np.concatenate([sine(60, a_, 0.1) for a_ in np.linspace(0.01, 0.4, 30)]); tr = sdm.level_tracks(rise, R)
assert set(tr) == {"lf", "mid", "hi"} and len(tr["lf"]) == 29, len(tr["lf"])
lf = np.array(tr["lf"]); assert np.all(np.diff(lf) > -0.5) and lf[-1] - lf[0] > 25, "a growing 60 Hz tone shows as a rising lf track"
assert max(tr["hi"]) < max(tr["lf"]) - 30 and max(tr["mid"]) < max(tr["lf"]) - 30, "and nothing in the other ranges"
tone_hi = sdm.level_tracks(sine(4000, 0.2, 3.0), R); assert max(tone_hi["hi"]) > max(tone_hi["lf"]) + 30
print("level tracks OK: 29 values for 3 s; a rising rumble rises in 'lf' only; a high tone shows in 'hi' only")
# 5. the whole fingerprint
t3 = np.arange(R * 3) / R; glide = (0.2 * np.sin(2 * np.pi * (30 * t3 + 5 * t3 ** 2))).astype(np.float32)        # 30 Hz gliding to 60 Hz over 3 s
fp = sdm.low_frequency_fingerprint(glide, R)
assert len(fp["third_db"]) == 27 and len(fp["third_db_prev"]) == 27 and len(fp["lf_db"]) == 115 and fp["lf_start_hz"] == 20 and fp["lf_step_hz"] == 2
assert set(fp["track_db"]) == {"lf", "mid", "hi", "hop_s"} and len(fp["peak_hz_track"]) == 6
pk = fp["peak_hz_track"]; expected = [30 + 10 * (0.25 + 0.5 * i) for i in range(6)]
assert all(abs(p_ - e) <= 5 for p_, e in zip(pk, expected)) and pk == sorted(pk), (pk, expected)
assert 52 <= fp["lf_peak_hz"] <= 62, fp["lf_peak_hz"]
js = json.dumps(fp, separators=(",", ":")); assert len(js) < 2600, len(js)
print("fingerprint OK: a 30 to 60 Hz glide is tracked (%s), the JSON is %d characters" % (pk, len(js)))
# 6. short and silent audio
assert sdm.low_frequency_fingerprint(np.zeros(100, np.float32), R) is None
one = sdm.low_frequency_fingerprint(sine(50, 0.2, 1.0), R); assert one["third_db_prev"] is None and len(one["peak_hz_track"]) == 2 and len(one["track_db"]["lf"]) == 9
quiet = sdm.low_frequency_fingerprint(np.zeros(R * 3, np.float32), R); assert quiet and all(np.isfinite(quiet["third_db"])) and quiet["lf_peak_prom_db"] == 0.0
short = sdm.low_frequency_fingerprint(sine(50, 0.2, 0.975), R); assert short and short["third_db_prev"] is None
print("short audio OK: just under a second gives a fingerprint without the 'previous second'; silence gives finite numbers; under 0.2 s gives nothing")
# 7. it rides along in the capture, from the RAW microphone audio, and cannot break it
FakeInterp.layout = "full"; FakeInterp.scores = {301: 0.3, 294: 0.5}
dl = make(capture_features=True, normalize=True); feed(dl, 4.0, 0.05, freq=60); cl = dl.classify()["capture"]
assert cl["v"] == 2 and cl["lowfreq"] and len(cl["lowfreq"]["third_db"]) == 27
k63 = centers.index(63); assert int(np.argmax(cl["lowfreq"]["third_db"])) == k63 and abs(cl["lowfreq"]["lf_peak_hz"] - 60) <= 2
assert max(cl["lowfreq"]["third_db"]) < -25, "levels are of the raw (quiet) microphone audio, not the normalised copy"
total = len(json.dumps(cl, separators=(",", ":"))); assert total < 8000, total
orig_fp = sdm.low_frequency_fingerprint
sdm.low_frequency_fingerprint = lambda *a, **k: (_ for _ in ()).throw(RuntimeError("fft"))
dl2 = make(capture_features=True); feed(dl2, 4.0, 0.3); r_ = dl2.classify(); sdm.low_frequency_fingerprint = orig_fp
assert r_["capture"]["lowfreq"] is None and r_["capture"]["feature_kind"] == "embedding" and r_["audio_group"] == "car", "a fingerprint failure leaves the rest of the capture and the classification intact"
print("capture OK: version 2, fingerprint from the raw audio (a 60 Hz tone peaks in the 63 Hz band), %d characters in all; a failure in it costs only itself" % total)
import time as _t; a0 = _t.perf_counter(); [sdm.low_frequency_fingerprint(glide, R) for _ in range(20)]; per = (_t.perf_counter() - a0) / 20 * 1000
assert per < 150, per; print("speed OK: %.0f ms per event on this machine (the Pi will be several times slower, still far below the classifier itself)" % per)
print("ALL LOWFREQ CHECKS OK")

print("ALL CAPTURE LOGIC OK")

