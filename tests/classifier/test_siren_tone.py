"""Synthetic check of siren_tone(): sirens (wail, yelp, hi-lo, near and far, clipped) must be found; traffic, engines,
horns, brake squeal and an alarm beep must not. Synthetic sounds only: real siren recordings are the real test."""
import sys, types
import numpy as np

sys.modules.setdefault("sounddevice", types.ModuleType("sounddevice"))
m = types.ModuleType("ai_edge_litert"); mi = types.ModuleType("ai_edge_litert.interpreter"); mi.Interpreter = object
m.interpreter = mi; sys.modules["ai_edge_litert"] = m; sys.modules["ai_edge_litert.interpreter"] = mi
import siren_detector as sdm

R = 16000; T = 6.0; t = np.arange(int(R * T)) / R
rng = np.random.default_rng(1)


def norm(x): return x / (np.sqrt(np.mean(x ** 2)) + 1e-12)


def traffic():
  brown = np.cumsum(rng.standard_normal(len(t))); brown -= np.convolve(brown, np.ones(400) / 400, 'same')
  white = rng.standard_normal(len(t))
  pinkish = np.convolve(white, np.exp(-np.arange(30) / 6.0), 'same')
  return norm(norm(brown) * 3 + norm(pinkish))


def tone_from_freq(f, square=True):
  ph = 2 * np.pi * np.cumsum(f) / R
  return norm(np.tanh(3 * np.sin(ph)) if square else np.sin(ph))


def wail(): return tone_from_freq(1150 + 450 * np.sin(2 * np.pi * t / 5.0))
def yelp(): return tone_from_freq(1150 + 450 * np.sin(2 * np.pi * 3.3 * t))
def hilo(): return tone_from_freq(np.where((t // 0.55) % 2 == 0, 650.0, 950.0))
def doppler(x, v=12.0):  # pass-by: pitch falls ~7% and level peaks at the middle
  shift = np.where(t < T / 2, 1 + v / 343, 1 - v / 343)
  env = 1 / (1 + ((t - T / 2) / 1.2) ** 2)
  return x, env, shift


def passing(kind_freq):
  f = kind_freq * np.where(t < T / 2, 1 + 12 / 343, 1 - 12 / 343)
  env = 0.3 + 1 / (1 + ((t - T / 2) / 1.0) ** 2)
  return norm(np.tanh(3 * np.sin(2 * np.pi * np.cumsum(f) / R)) * env)


def engine(f0_lo=40, f0_hi=160, harmonics=60, noise=0.5):
  f0 = f0_lo + (f0_hi - f0_lo) * np.clip(np.sin(np.pi * t / 2.5), 0, 1)   # rev up and back down, twice
  ph = 2 * np.pi * np.cumsum(f0) / R
  x = sum(np.sin(k * ph + rng.uniform(0, 6)) / k ** 0.7 for k in range(1, harmonics + 1))
  return norm(norm(x) + noise * traffic())


def clip(x, gain=4.0): return np.clip(x * gain / np.max(np.abs(x)), -1, 1)


def mix(sig, snr): return norm(sig) * snr + traffic()


cases = {
  # name: (audio, expected)
  'wail, loud':                (mix(wail(), 2.0), True),
  'wail, even with traffic':   (mix(wail(), 1.0), True),
  'wail, clipped mic':         (clip(mix(wail(), 1.5)), True),
  'yelp, loud':                (mix(yelp(), 2.0), True),
  'yelp, clipped mic':         (clip(mix(yelp(), 1.5)), True),
  'hi-lo':                     (mix(hilo(), 1.5), True),
  'hi-lo, clipped mic':        (clip(mix(hilo(), 1.5)), True),
  'traffic rumble only':       (traffic(), False),
  'traffic rumble, clipped':   (clip(traffic(), 6), False),
  'revving engine':            (engine(), False),
  'revving engine, clipped':   (clip(engine(), 5), False),
  'motorcycle (fewer, strong harmonics)': (engine(60, 220, 25, 0.3), False),
  'car horn passing (dual 420/520)': (mix(passing(420) + passing(520), 2.0), False),
  'brake squeal, steady 1.2 kHz': (mix(tone_from_freq(np.full(len(t), 1200.0), square=False), 2.0), False),
  'alarm beep 1 kHz on/off':   (mix(tone_from_freq(np.full(len(t), 1000.0)) * ((t * 2) % 1 < 0.5), 2.0), False),
}

bad = 0
for name, (x, want) in cases.items():
  r = sdm.siren_tone(x.astype(np.float32), R)
  ok = r['is_siren'] == want
  bad += not ok
  print(f"{'OK ' if ok else 'BAD'} {name:40s} -> {r['is_siren']!s:5s} tonal {r['tonal_frac']:.2f} range {r['range_hz']:6.0f} Hz "
        f"smooth {r['smooth']:.2f} ({r['f_lo']}-{r['f_hi']} Hz)")

# 3 s window (what an event right after start-up may have): a wail still counts
r = sdm.siren_tone(mix(wail(), 1.5)[-3 * R:].astype(np.float32), R); print('3 s wail:', r['is_siren'], r['range_hz']); bad += not r['is_siren']
assert sdm.siren_tone(np.zeros(8000, np.float32))['is_siren'] is False
print('FAILURES:', bad); sys.exit(1 if bad else 0)
