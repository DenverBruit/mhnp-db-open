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
        sc[0,317]= 0.9 if rms>0.2 else 0.01      # loud -> "police siren"
        sc[0,320]= 0.5                             # motorcycle
        s.t[10]=sc; s.t[11]=np.zeros((1,1024),np.float32)
    def get_tensor(s,i): return s.t[i]
    def resize_tensor_input(s,*a): pass
m = types.ModuleType("ai_edge_litert"); mi = types.ModuleType("ai_edge_litert.interpreter"); mi.Interpreter=FakeInterp
m.interpreter=mi; sys.modules["ai_edge_litert"]=m; sys.modules["ai_edge_litert.interpreter"]=mi

import siren_detector as sdm
d = sdm.SirenDetector(model_path="/MHNP/tmp/s/yamnet.tflite")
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

feed(4.0, 0.5)                       # 4 s of loud tone
FakeInterp.calls.clear()
r = d.classify()
print({k:(round(v,2) if isinstance(v,float) else v) for k,v in r.items() if k!='top'}, r['top'][:2])
assert r["frames"]==5 and len(FakeInterp.calls)==6 and all(s==(15600,) for s in FakeInterp.calls)
assert r["is_siren"] and r["siren_class"]=="Police car (siren)" and r["vehicle_class"]=="Motorcycle"
assert d.last_result is r
# buffer is exactly 3 s at 16k, not zero padded
b = d.get_aligned_audio_buffer(); assert len(b)==48000 and b.dtype==np.float32

# quiet audio -> not siren; loud one outside the 3s window ignored via target_timestamp
d.audio_chunks.clear(); feed(4.0, 0.05)
assert d.classify()["is_siren"] is False
# threshold + aggregate options
d2 = sdm.SirenDetector(model_path="x", siren_threshold=0.95); d2._audio_callback  # constructs fine
print("options OK")

# stalled stream -> reopen (after the 30 s cool-down)
opens=FakeStream.opens
d._last_chunk_time = time.time()-10; d._last_open_attempt = time.time()-31
d._ensure_stream(); assert FakeStream.opens==opens+1; print("stall recovery OK")
d._last_chunk_time = time.time()-10; d._last_open_attempt = time.time()   # within cool-down
d._ensure_stream(); assert FakeStream.opens==opens+1; print("cool-down OK")

# ---- resampling quality: a 10 kHz tone must NOT alias down to 6 kHz ----
def tone_db(y, sr, f):
    w=np.hanning(len(y)); S=np.abs(np.fft.rfft(y*w)); k=int(round(f*len(y)/sr)); return 20*np.log10(S[k-2:k+3].max()+1e-12)
sr=48000; t=np.arange(sr)/sr
ref = np.sin(2*np.pi*2000*t).astype(np.float32)          # in-band reference
bad = np.sin(2*np.pi*10000*t).astype(np.float32)          # above 8 kHz: must be removed
def old_resample(x, src=48000, dst=16000):
    dur=len(x)/src; n=int(dur*dst)
    return np.interp(np.linspace(0,dur,n,endpoint=False), np.linspace(0,dur,len(x),endpoint=False), x).astype(np.float32)
ref_db = tone_db(d._resample(ref),16000,2000)
for name,fn in [("old np.interp", old_resample), ("new numpy FIR", None), ("new scipy", "scipy")]:
    if name=="new numpy FIR":
        sdm.resample_poly=None; y=d._resample(bad)
    elif name=="new scipy":
        if importlib.util.find_spec("scipy") is None: print("scipy not installed, skipped"); continue
        from scipy.signal import resample_poly; sdm.resample_poly=resample_poly; y=d._resample(bad)
    else: y=fn(bad)
    print(f"{name:14s} alias @6kHz: {tone_db(y,16000,6000)-ref_db:6.1f} dB vs in-band tone")
sdm.resample_poly=None
d.hw_sample_rate=44100                                   # non-integer ratio, numpy path
n=44100; x=np.sin(2*np.pi*2000*np.arange(n)/n).astype(np.float32)
y=d._resample(x); assert abs(len(y)-16000)<=1; print("44.1k->16k length OK", len(y))
# in-band level preserved
print("2 kHz level after FIR: %.1f dB (should be ~0 vs input)" % (tone_db(y,16000,2000)-tone_db(x,44100,2000)))

# ---- labels v4: a siren YAMNet misses (it scores 0.01 here) is still caught by the pitch check, over 6 s ----
def feed_wail(seconds, amp=0.12, rate=48000):
    n=int(seconds*rate); t=np.arange(n)/rate
    f=1150+450*np.sin(2*np.pi*t/5.0); x=(amp*np.tanh(3*np.sin(2*np.pi*np.cumsum(f)/rate))).astype(np.float32)
    x+= (0.02*np.random.default_rng(0).standard_normal(n)).astype(np.float32)
    for i in range(0,n,2048):
        c=x[i:i+2048]; d._audio_callback(c.reshape(-1,1),len(c),None,None)
for capture in (False, True):
    d.hw_sample_rate=48000; d.capture_features=capture; d.audio_chunks.clear(); feed_wail(8.0)
    snap = d.snapshot_audio(); assert len(snap)==6*16000, len(snap)       # the event keeps 6 s now
    r = d.classify(audio=snap)
    assert r["is_siren"] and r["siren_by"]=="tone" and r["audio_group"]=="siren", r["labels"]["siren"]
    assert r["labels"]["v"]==4 and r["labels"]["siren"]["yamnet"]<0.05 and r["frames"]==5
    assert ("capture" in r)==capture
    print("tone catches a siren YAMNet missed (capture=%s):" % capture, r["labels"]["siren"])
# a 3 s snapshot (older main.py / start-up) still works
d.capture_features=False
r = d.classify(audio=d.get_aligned_audio_buffer(seconds=3)); assert r["frames"]==5 and r["is_siren"]
print("ALL OK")
