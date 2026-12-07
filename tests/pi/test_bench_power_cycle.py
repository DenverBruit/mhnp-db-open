"""bench_power_cycle.py (the 50-cycle power-switch test run on a meter): it counts how many cycles the sensor answered, gave a valid
reading and really reset (SCRATCH marker gone), reports a sensor that kept its value (still back-powered), an under-voltage the Pi
reports, a refused run while the monitor is running, and never leaves the sensor switched off."""
import sys
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("import main, siren_detector as sdm")[0])
import main
import bench_power_cycle as bpc

main.time.sleep = lambda s: None
bpc.time.sleep = lambda s: None

class Sensor:
    """A sensor with a SCRATCH register. keeps=True: a power cycle doesn't clear it. dead_on: cycles after which it never answers."""
    scratch = 0x01
    keeps = False
    dead_on = ()
    cycle_no = 0
    zeros_on = ()
    def __init__(s, n): pass
    def read_byte_data(s, a, r):
        if Sensor.cycle_no in Sensor.dead_on: raise OSError(121, "Remote I/O error")
        if r == main.REG_VERSION: return 0xA0
        if r == main.REG_SCRATCH: return Sensor.scratch
        return 0
    def write_byte_data(s, a, r, v):
        if r == main.REG_SCRATCH: Sensor.scratch = v
    def read_i2c_block_data(s, a, r, n):
        if Sensor.cycle_no in Sensor.zeros_on: return [0, 0, 0, 0, 0, 0][:n]
        if r == main.REG_UNIQUE_ID: return [1, 2, 3, 4][:n]
        return [80, 5, 90, 10, 100, 0][:n]
    def close(s): pass
main.smbus2.SMBus = Sensor

class L:
    def warning(self, *a): pass
    def info(self, *a): pass
    def error(self, *a): pass
    def exception(self, *a): pass
main.log = L()

class Power:
    """Stands in for SensorPower: counts the cycles, clears the sensor's register like a real power cycle (unless keeps)."""
    enabled = True
    def __init__(s): s.powered, s.cycles, s.expect_reset, s.powered_at = None, 0, False, None
    def power_on(s): s.powered = True
    def settle_remaining(s): return 0.0
    def cycle(s, why):
        s.cycles += 1; Sensor.cycle_no = s.cycles; s.powered = False
        if not Sensor.keeps: Sensor.scratch = 0x01
        s.powered = True; s.expect_reset = True

def go(cycles=5, thr=(0x0, 0x0), **kw):
    Sensor.scratch, Sensor.keeps, Sensor.dead_on, Sensor.cycle_no, Sensor.zeros_on = 0x01, False, (), 0, ()
    for k, v in kw.items(): setattr(Sensor, k, v)
    main.sensor_power = Power()
    seq = list(thr)
    bpc.get_throttled = lambda: seq.pop(0) if len(seq) > 1 else seq[0]
    out = []
    res = bpc.run(main, cycles, read_seconds=0.0, say=out.append)
    code = bpc.verdict(res, say=out.append)
    return res, code, out, main.sensor_power

# 1. a healthy sensor: every cycle answers, reads valid, confirms the reset; exit 0; power left on
res, code, out, sp = go(5)
assert (res["answered"], res["valid"], res["reset_confirmed"], res["kept_power"]) == (5, 5, 5, 0), res
assert code == 0 and sp.cycles == 5 and sp.powered is True and any(l.startswith("PASS") for l in out), out
print("healthy: 5 of 5 answered, valid and reset, exit 0, power left on")

# 2. a sensor that never answers after cycle 3: counted, exit 1, power still left on
res, code, out, sp = go(5, dead_on=(3,))
assert res["answered"] == 4 and code == 1 and sp.powered is True
assert any("did not answer after 1 of 5" in l for l in out), out
print("one cycle with no answer: reported, exit 1")

# 3. a sensor that answers but reads zeros (not valid yet) after cycle 2
res, code, out, sp = go(4, zeros_on=(2,))
assert res["valid"] == 3 and code == 1 and any("no valid reading" in l for l in out), out
print("zeros instead of a reading: reported, exit 1")

# 4. a sensor still back-powered: it keeps its marker through every cycle
res, code, out, sp = go(3, keeps=True)
assert res["kept_power"] == 3 and res["reset_confirmed"] == 0 and code == 1
assert any("did not lose power" in l and "TCA4307" in l for l in out), out
print("a sensor that keeps its value: reported with the fix, exit 1")

# 5. the Pi reports an under-voltage during the test (bit 16 newly set)
res, code, out, sp = go(3, thr=(0x0, 0x0, 0x10000, 0x10000))
assert code == 1 and any("under-voltage" in l for l in out), out
# already flagged before the test started: not blamed on the test
res, code, out, sp = go(3, thr=(0x10000,))
assert code == 0, out
# no vcgencmd at all: still runs, says so
res, code, out, sp = go(3, thr=(None,))
assert code == 0 and any("unavailable" in l for l in out), out
print("under-voltage: flagged when new, not blamed when it was already there, tolerated when vcgencmd is missing")

# 6. refuses while the monitor service is running, and without a power pin
bpc.service_running = lambda: True
assert bpc.cli(["--cycles", "1"]) == 2
bpc.service_running = lambda: False
main.sensor_power = main.SensorPower(None, None)
assert bpc.cli(["--cycles", "1"]) == 2
print("refused while the monitor runs and when there is no power pin")

# 7. a cycle that raises still leaves the sensor powered
class Boom(Power):
    def cycle(s, why): raise RuntimeError("pinctrl died")
main.sensor_power = Boom()
bpc.get_throttled = lambda: 0
try:
    bpc.run(main, 3, 0.0, say=lambda m: None)
    raise AssertionError("should have raised")
except RuntimeError:
    assert main.sensor_power.powered is True
print("power is switched back on even if a cycle fails")
print("ok")
