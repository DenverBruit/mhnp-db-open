"""Sensor power-up: readings wait out the settle time after we switch the sensor on (the maker: it talks after ~100 ms but its
sound readings need about a second), and the SCRATCH test register shows whether a power cycle really reset the sensor."""
import sys
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("import main, siren_detector as sdm")[0])
import main

class Clock:
    t = 1000.0
    @staticmethod
    def monotonic(): return Clock.t
    @staticmethod
    def sleep(s): Clock.t += s
real_time = main.time
main.time = Clock

class Bus:
    """A sensor with a SCRATCH register. keeps=True: it doesn't lose the value when 'power cycled' (still back-powered)."""
    scratch = 0x01
    log = []
    def __init__(s, n): pass
    def read_byte_data(s, a, r):
        if r == main.REG_VERSION: return 0xA0   # legacy sensor (main.EXPECTED_VERSION went away with PR #26)
        if r == main.REG_SCRATCH: return Bus.scratch
        return 0
    def write_byte_data(s, a, r, v):
        if r == main.REG_SCRATCH: Bus.scratch = v
    def read_i2c_block_data(s, a, r, n): return [1, 2, 3, 4][:n]
    def close(s): pass
main.smbus2.SMBus = Bus

warnings, infos = [], []
class L:
    def warning(self, m, *a): warnings.append(m % a if a else m)
    def info(self, m, *a): infos.append(m % a if a else m)
    def error(self, *a): pass
    def exception(self, *a): pass
main.log = L()
sp = main.SensorPower(None, None)
main.sensor_power = sp

# 1. settle: nothing to wait for when we never switched the sensor on (it has been powered since boot)
s = main.SoundSensor(1, 0x48)
t0 = Clock.t
s.open()
assert Clock.t - t0 < 0.1, "waited although the sensor was not switched on by us"
# 2. just switched on: open() waits out the rest of the settle time, not all of it again
sp.powered_at = Clock.t - 0.5
t0 = Clock.t
s.open()
assert abs((Clock.t - t0) - (main.SENSOR_SETTLE_SECONDS - 0.5)) < 1e-6, Clock.t - t0   # total since power-on = the settle time
# 3. long since switched on: no wait
sp.powered_at = Clock.t - 60
t0 = Clock.t
s.open()
assert Clock.t - t0 < 0.1
print("settle: open() waits only what is left of the settle time after a power-on")

# 4. SCRATCH: the first open writes the marker; a plain reconnect keeps it and says nothing
Bus.scratch = 0x01; warnings.clear(); infos.clear(); sp.powered_at = None
s = main.SoundSensor(1, 0x48)
s.open(); assert Bus.scratch == main.SCRATCH_MARKER and s.marker_set
s.open(); assert not warnings and not [m for m in infos if "Power cycle" in m]
# 5. a power cycle that really reset the sensor: confirmed
sp.expect_reset = True; Bus.scratch = 0x01
s.open()
assert any("Power cycle confirmed" in m for m in infos) and not warnings and not sp.expect_reset
assert Bus.scratch == main.SCRATCH_MARKER
# 6. a power cycle after which the marker is still there: the sensor never lost power
sp.expect_reset = True
s.open()
assert any("did not fully lose power" in m for m in warnings), warnings
# 7. a reset nobody asked for
warnings.clear(); Bus.scratch = 0x01
s.open()
assert any("reset by itself" in m for m in warnings), warnings
# 8. a sensor that is not answering yet leaves the check for the next open
sp.expect_reset = True; warnings.clear(); infos.clear()
orig = Bus.read_byte_data
def flaky(self, a, r):
    if r == main.REG_SCRATCH: raise OSError(121, "Remote I/O error")
    return orig(self, a, r)
Bus.read_byte_data = flaky
s.open(); assert sp.expect_reset and not warnings
Bus.read_byte_data = orig
# 9. never on a version this code doesn't know: no writes
Bus.scratch = 0x01; s2 = main.SoundSensor(1, 0x48)
Bus.read_byte_data = lambda self, a, r: 0xB3 if r == main.REG_VERSION else orig(self, a, r)
s2.open(); assert Bus.scratch == 0x01 and not s2.marker_set
Bus.read_byte_data = orig
print("reset check: marker written once, power cycle confirmed or flagged, stray resets noticed, unknown versions untouched")

# 10. SensorPower stamps the power-on and asks for the reset check
spw = main.SensorPower.__new__(main.SensorPower)
spw.power_gpio, spw.en_gpio, spw.enabled, spw.last_cycle = 27, None, True, float("-inf")
spw.powered_at, spw.expect_reset = None, False
spw._run = lambda *a: True
spw.OFF_SECONDS = 3.0
spw.cycle("test")
assert spw.expect_reset and spw.powered_at is not None
assert 0 < spw.settle_remaining() <= main.SENSOR_SETTLE_SECONDS
Clock.t += 10
assert spw.settle_remaining() == 0.0
print("SensorPower: a cycle stamps the power-on time and expects a reset")
main.time = real_time
