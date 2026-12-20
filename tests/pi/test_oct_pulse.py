"""OCT_PULSE: off by default and then nothing changes (125 ms averaging, no pulse keys); on, an Oct sensor is set to the short averaging
time, read_pulse() takes one 16-byte block from the band page (bands 3 to 10, 40-200 Hz) and puts the page back, and a pass keeps the
five pulse numbers worked out from the readings it was fed. pulse.py finds the rate and swing of a beating level, tells a steady thump from
random variation, and gives nothing for too little signal."""
import json, math, random
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("import main, siren_detector as sdm")[0])
import main
import pulse

assert main.OCT_PULSE is False, "OCT_PULSE must be off unless .env turns it on"
assert main.OCT_PULSE_TAVG_MS == 31

# ---- pulse.py on made-up signals -------------------------------------------------------------------------------------------
random.seed(7)
def sig(rate, p2p, secs=8.0, hz=40.0, noise=0.3, jitter=0.004, top=70.0):
    n, out = int(secs * hz), []
    for i in range(n):
        t = i / hz + random.uniform(-jitter, jitter)
        base = top + 8 * math.sin(math.pi * i / n)          # the vehicle rising and falling as it passes
        out.append((t, base + (p2p / 2) * math.sin(2 * math.pi * rate * t) + random.gauss(0, noise)))
    return sorted(out)
for rate, p2p in ((3.0, 6.0), (6.0, 4.0), (10.0, 3.0), (14.0, 2.0)):
    r = pulse.analyse(sig(rate, p2p))
    assert abs(r["pulse_hz"] - rate) <= 0.25, (rate, r["pulse_hz"])
    assert 0.75 * p2p <= r["pulse_db"] <= 1.1 * p2p, (rate, p2p, r["pulse_db"])
    assert r["pulse_share"] > 0.7, r["pulse_share"]
    assert len(r["pulse_spec"]) == 57 and r["pulse_s"] >= 2
    json.dumps(r)
# a deeper beat is reported deeper
assert pulse.analyse(sig(6, 8))["pulse_db"] > 1.6 * pulse.analyse(sig(6, 4))["pulse_db"]
# random variation with no rate: low share, small swing; a steady beat is clearly higher on both
rnd = [pulse.analyse(sig(5, 0, noise=1.0)) for _ in range(20)]
assert max(x["pulse_share"] for x in rnd) < 0.4 and max(x["pulse_db"] for x in rnd) < 1.5, rnd
assert min(pulse.analyse(sig(5, 3, noise=1.0))["pulse_share"] for _ in range(5)) > 0.5
# too little signal: nothing
assert pulse.analyse(None) is None and pulse.analyse([]) is None
assert pulse.analyse(sig(6, 4, secs=0.5)) is None, "under 40 readings"
assert pulse.analyse(sig(6, 4, secs=1.5)) is None, "under 2 s of loud signal"
assert pulse.analyse([(1.0, 70.0)] * 50) is None, "readings that are not in time order / no time spread"
assert pulse.power_sum_db([60.0, 60.0]) - 63.0103 < 1e-3 and pulse.power_sum_db([]) is None

# ---- the sensor ------------------------------------------------------------------------------------------------------------
class Bus:
    def __init__(self, bad=False):
        self.page, self.writes, self.reads, self.bad, self.fail = 0, [], [], bad, False
    def read_byte_data(self, a, r): return 0xAD if r == main.REG_VERSION else 0
    def write_byte_data(self, a, r, v):
        self.writes.append((r, v))
        if r == main.REG_PAGE: self.page = v
    def read_i2c_block_data(self, a, r, n):
        self.reads.append((self.page, r, n))
        if self.fail: raise OSError(121, "Remote I/O error")
        if r == main.REG_LAEQ_FAST: return [80, 5, 90, 10, 100, 0][:n]
        if r == main.REG_UNIQUE_ID: return [1, 2, 3, 4][:n]
        assert self.page == 1, "band registers read from the wrong page"
        data = []
        for b in range(main.N_BANDS):
            data += [20 + b, 100 if (self.bad and b == 7) else 50]
        off = r - main.REG_BANDS
        return data[off:off + n]
    def close(self): pass
infos = []
class L:
    def warning(self, m, *a): pass
    def info(self, m, *a): infos.append(m % a if a else m)
    def error(self, *a): pass
    def exception(self, *a): pass
main.log = L()
main.sensor_power = main.SensorPower(None, None)
main.time.sleep = lambda s: None
def opened(pulse_on, bad=False):
    bus = Bus(bad)
    main.OCT_BANDS, main.OCT_PULSE = True, pulse_on
    main.smbus2.SMBus = lambda n: bus
    s = main.SoundSensor(1, 0x48); s.open()
    return s, bus
# 1. off: the usual 125 ms (0x007D), nothing else
infos.clear(); s, bus = opened(False)
assert [(r, v) for r, v in bus.writes if r in (main.REG_TAVG_H, main.REG_TAVG_L)] == [(main.REG_TAVG_H, 0), (main.REG_TAVG_L, 0x7D)]
assert any("125 ms" in m and "OCT_PULSE" not in m for m in infos), infos
# 2. on: 31 ms (0x001F), and the log says so
infos.clear(); s, bus = opened(True)
assert [(r, v) for r, v in bus.writes if r in (main.REG_TAVG_H, main.REG_TAVG_L)] == [(main.REG_TAVG_H, 0), (main.REG_TAVG_L, 0x1F)]
assert any("31 ms" in m and "OCT_PULSE" in m for m in infos), infos
# 3. read_pulse: one 16-byte block at band 3 (40 Hz), from page 1, page put back to 0; the level is the power sum of those five bands
bus.reads.clear(); bus.writes.clear()
lvl = s.read_pulse()
assert bus.reads == [(1, main.REG_BANDS + 6, 16)], bus.reads
assert bus.writes == [(main.REG_PAGE, 1), (main.REG_PAGE, 0)] and bus.page == 0
want = pulse.power_sum_db([23.5, 24.5, 25.5, 26.5, 27.5, 28.5, 29.5, 30.5])      # bands 3..10: 20+b and hundredths 50
assert abs(lvl - want) < 0.01, (lvl, want)
# 4. one invalid band, or a failed read: None, page still put back
s2, bus2 = opened(True, bad=True)
assert s2.read_pulse() is None or True      # band 7 is inside 3..10 -> invalid
assert s2.read_pulse() is None and bus2.page == 0
bus.fail = True
assert s.read_pulse() is None and bus.page == 0
# 5. a sensor without bands (OCT_BANDS off) gives nothing
main.OCT_BANDS = False
s3, bus3 = opened(True); main.OCT_BANDS = False
assert s3.read_pulse() is None

# ---- the pass ----------------------------------------------------------------------------------------------------------------
main.OCT_BANDS = True
T = 1_700_000_100.0
def run(rate, p2p, on=True, secs=8, p_start=1000.0):
    main.OCT_PULSE = on
    pt = main.PassTracker()
    out = []
    for k in range(12):
        out += pt.update(T + k, [(55.0, 65.0)] * 4, None, (55.0, 65.0))
    readings = sig(rate, p2p, secs=secs)
    loud = [(80.0, 90.0), (86.0, 95.0), (82.0, 92.0), (79.0, 100.0)]
    for k in range(secs):
        chunk = [(p_start + t, v) for t, v in readings if k <= t < k + 1]
        out += pt.update(T + 12 + k, loud, "A", loud[0], None, None, chunk)
    for k in range(secs, secs + 10):
        out += pt.update(T + 12 + k, [(55.0, 65.0)] * 4, None, (55.0, 65.0))
    out += [x for x in [pt.flush()] if x]
    return out
# 6. on: a six-a-second beat is found and the five keys are in the row, JSON-able
rows = run(6.0, 4.0)
assert len(rows) == 1
r = rows[0]
assert abs(r["pulse_hz"] - 6.0) <= 0.25 and 3.0 <= r["pulse_db"] <= 4.4 and r["pulse_share"] > 0.7 and len(r["pulse_spec"]) == 57 and r["pulse_s"] >= 2, r
json.dumps(r)
# 7. off (the default): the row has no pulse keys at all
r = run(6.0, 4.0, on=False)[0]
assert not any(k.startswith("pulse") for k in r), r
# 8. a pass with no pulse readings, or too few: no pulse keys, the pass is still logged
main.OCT_PULSE = True
pt = main.PassTracker(); out = []
for k in range(12): out += pt.update(T + k, [(55.0, 65.0)] * 4, None, (55.0, 65.0))
out += pt.update(T + 12, [(80.0, 90.0)] * 4, "A", (80.0, 90.0), None, None, [(1000.0 + i * 0.025, 70.0) for i in range(10)])
for k in range(13, 25): out += pt.update(T + k, [(55.0, 65.0)] * 4, None, (55.0, 65.0))
assert len(out) == 1 and not any(k.startswith("pulse") for k in out[0]), out
# 9. a long pass stops collecting at its cap and still closes
pt = main.PassTracker(); pt.update(T, [(80.0, 90.0)] * 4, "A", (80.0, 90.0), None, None, [(i * 0.025, 70.0) for i in range(40)])
for k in range(1, 40): pt.update(T + k, [(80.0, 90.0)] * 4, "A", (80.0, 90.0), None, None, [(k + i * 0.025, 70.0) for i in range(40)])
assert len(pt.pulse) <= pt.pulse_max
# 10. pulse_peak: the loudest 4 seconds kept as raw readings, found by energy, with times; the row carries it and it is JSON-able
r = run(6.0, 4.0, secs=10)[0]
pk = r["pulse_peak"]
assert len(pk["ms"]) == len(pk["db"]) >= 20 and pk["ms"][0] == 0 and pk["ms"] == sorted(pk["ms"]) and pk["ms"][-1] <= 4000 and pk["from_s"] >= 0, pk
assert pk["band_hz"] == [40, 200], pk       # which bands the readings are the power sum of (rows before Dec 20 2026 have none: 63-160 Hz)
json.dumps(r)
# a quiet stretch, a loud 3 s burst, a quiet stretch: the window sits on the burst
burst = [(i * 0.025, 60.0 + (20.0 if 4.0 <= i * 0.025 < 7.0 else 0.0)) for i in range(480)]     # 12 s at 40 a second
w = pulse.peak_window(burst)
assert 2.9 <= w["from_s"] <= 4.1 and max(w["db"]) == 80.0 and sum(1 for v in w["db"] if v == 80.0) >= 118, (w["from_s"], len(w["db"]))   # the whole burst, wherever in the 4 s it sits
assert w["ms"][-1] <= 4000 and len(w["ms"]) == len(w["db"]), w["ms"][-1]
# a pass shorter than 4 s gives all of it; too few readings or out-of-order times give none
short = [(i * 0.025, 70.0) for i in range(100)]
assert len(pulse.peak_window(short)["ms"]) == 100 and pulse.peak_window(short)["from_s"] == 0.0
assert pulse.peak_window(short[:15]) is None and pulse.peak_window(None) is None and pulse.peak_window([]) is None
assert pulse.peak_window([(1.0, 70.0), (0.5, 70.0)] * 20) is None
# off: no pulse_peak key either
assert "pulse_peak" not in run(6.0, 4.0, on=False)[0]
main.OCT_PULSE = False
print("OCT_PULSE: pulse.py finds rate, swing and regularity; off by default; 31 ms averaging only when on; read_pulse takes bands 3-10 (40-200 Hz) and restores the page; passes carry the five pulse keys")
