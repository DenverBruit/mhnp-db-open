"""Oct band recording (OCT_BANDS=1): only on an Oct sensor (VERSION 0xAD), TAVG set to 125 ms on every open, the 27 third-octave
levels read from PAGE 1 in two block reads and the page always put back to 0, all-or-nothing validity, bands read only for loud
readings, and each pass keeps the bands of the very reading where it peaked in dBA and where it peaked in dBC. On by default
but only ever acts on an Oct sensor; OCT_BANDS=0 turns it off; a legacy sensor or a pass without bands is exactly as before. The sensor
model (legacy / Oct / unknown) and what is recorded (off / peaks / series) go in the alive message."""
import sys
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("import main, siren_detector as sdm")[0])
import main

assert main.OCT_BANDS is True, "OCT_BANDS is on by default (it acts only on an Oct sensor); OCT_BANDS=0 switches it off"

class Bus:
    """An I2C bus with a PAGE register: page 1 shows 27 bands, level 20 + band number, as integer + hundredths bytes."""
    def __init__(self, version=0xAD):
        self.version, self.page, self.writes, self.reads, self.fail_read = version, 0, [], [], False
        self.bad_band = None   # band number to make invalid (hundredths byte over 99)
    def read_byte_data(self, a, r):
        return self.version if r == main.REG_VERSION else 0
    def write_byte_data(self, a, r, v):
        self.writes.append((r, v))
        if r == main.REG_PAGE: self.page = v
    def read_i2c_block_data(self, a, r, n):
        self.reads.append((self.page, r, n))
        assert n <= 32, "an SMBus block read holds at most 32 bytes"
        if self.fail_read: raise OSError(121, "Remote I/O error")
        if r == main.REG_LAEQ_FAST: return [80, 5, 90, 10, 100, 0][:n]
        if r == main.REG_UNIQUE_ID: return [1, 2, 3, 4][:n]
        assert self.page == 1, "band registers read from the wrong page"
        data = []
        for b in range(main.N_BANDS):
            data += [20 + b, 100 if b == self.bad_band else 50]
        off = r - main.REG_BANDS
        return data[off:off + n]
    def close(self): pass

warnings, infos = [], []
class L:
    def warning(self, m, *a): warnings.append(m % a if a else m)
    def info(self, m, *a): infos.append(m % a if a else m)
    def error(self, *a): pass
    def exception(self, *a): pass
main.log = L()
main.sensor_power = main.SensorPower(None, None)
main.time.sleep = lambda s: None

def opened(version=0xAD, on=True):
    bus = Bus(version)
    main.OCT_BANDS = on
    main.smbus2.SMBus = lambda n: bus
    s = main.SoundSensor(1, 0x48)
    s.open()
    return s, bus

# 1. switched off (OCT_BANDS=0): an Oct is opened exactly as before, nothing written but the usual start-up, and no bands
s, bus = opened(on=False)
assert not s.bands_on and s.read_bands() is None
assert not any(r in (main.REG_TAVG_H, main.REG_TAVG_L, main.REG_PAGE) for r, _ in bus.writes), bus.writes
# 2. on, legacy sensor: ignored
s, bus = opened(version=0xA0, on=True)
assert not s.bands_on and s.read_bands() is None
assert not any(r in (main.REG_TAVG_H, main.REG_TAVG_L, main.REG_PAGE) for r, _ in bus.writes)
# 3. on, Oct: page 0, then TAVG 125 ms high byte first (0x0000 then 0x007D)
infos.clear()
s, bus = opened()
assert s.bands_on
seq = [(r, v) for r, v in bus.writes if r in (main.REG_TAVG_H, main.REG_TAVG_L, main.REG_PAGE)]
assert seq == [(main.REG_PAGE, 0), (main.REG_TAVG_H, 0x00), (main.REG_TAVG_L, 0x7D)], seq
assert any("125 ms" in m for m in infos)
# 4. a reconnect sets TAVG again (the sensor forgets it when it resets)
bus.writes.clear(); s.open()
assert (main.REG_TAVG_L, 0x7D) in bus.writes
print("setup: off with OCT_BANDS=0, ignored on a legacy sensor, TAVG 125 ms on every Oct open")

# 5. reading: 27 values, 20.50 to 46.50, two block reads on page 1, page put back to 0
bus.reads.clear(); bus.writes.clear()
b = s.read_bands()
assert b == [round(20 + i + 0.5, 1) for i in range(27)], b
assert [(p, r, n) for p, r, n in bus.reads] == [(1, 0x64, 32), (1, 0x84, 22)], bus.reads
assert bus.writes == [(main.REG_PAGE, 1), (main.REG_PAGE, 0)] and bus.page == 0
# 6. an I2C error: None, the page is still put back, the level read still works
bus.fail_read = True; bus.writes.clear()
assert s.read_bands() is None and "I2C error" in s.last_bands_fail
assert bus.writes[-1] == (main.REG_PAGE, 0)
bus.fail_read = False
assert s.read_fast() == (80.05, 90.1)
# 7. one invalid band (hundredths byte over 99) throws the whole set away
bus.bad_band = 13
assert s.read_bands() is None and "invalid" in s.last_bands_fail
bus.bad_band = None
assert s.read_bands() is not None
print("read: 27 bands, two block reads, page restored on success and on error, all or nothing")

# --- passes ------------------------------------------------------------------------------------------------------------
def band(tag): return [float(tag)] * 27
def feed(with_bands=True):
    pt = main.PassTracker()
    out, t = [], 1_700_000_100.0
    for k in range(12):
        out += pt.update(t + k, [(55.0, 65.0)] * 4, None, (55.0, 65.0))
    # second 1: dBA peaks (86.0) in sample 1, dBC peaks (100.0) in sample 3: bands 1 and 3 belong to those readings
    samples = [(80.0, 90.0), (86.0, 95.0), (82.0, 92.0), (79.0, 100.0)]
    bands = [band(1), band(2), band(3), band(4)] if with_bands else None
    out += pt.update(t + 12, samples, "A", (84.0, 96.0), None, bands)
    # second 2: quieter, but its bands must not replace the pass's peak bands
    out += pt.update(t + 13, [(78.0, 88.0)] * 4, None, (78.0, 88.0), None, [band(9)] * 4 if with_bands else None)
    for k in range(14, 22):
        out += pt.update(t + k, [(55.0, 65.0)] * 4, None, (55.0, 65.0))
    out += [x for x in [pt.flush()] if x]
    return out
rows = feed()
assert len(rows) == 1, rows
r = rows[0]
assert r["max_dba"] == 86.0 and r["max_dbc"] == 100.0
assert r["bands_at_max_dba"] == band(2) and r["bands_at_max_dbc"] == band(4), r
# a later, louder second moves both the peak and its bands
pt = main.PassTracker(); t = 1_700_000_100.0; out = []
for k in range(12): out += pt.update(t + k, [(55.0, 65.0)] * 4, None, (55.0, 65.0))
out += pt.update(t + 12, [(80.0, 90.0)] * 4, "A", (80.0, 90.0), None, [band(1)] * 4)
out += pt.update(t + 13, [(86.0, 99.0)] * 4, "A", (86.0, 99.0), None, [band(2)] * 4)
for k in range(14, 24): out += pt.update(t + k, [(55.0, 65.0)] * 4, None, (55.0, 65.0))
out += [x for x in [pt.flush()] if x]
assert out[0]["bands_at_max_dba"] == band(2) and out[0]["bands_at_max_dbc"] == band(2), out
# no bands (legacy, or off): the row is exactly the old row, no band keys
plain = feed(with_bands=False)[0]
assert "bands_at_max_dba" not in plain and "bands_at_max_dbc" not in plain
assert {k: v for k, v in r.items() if not k.startswith("bands_")} == plain
# a peak whose reading had no bands is stored without them, never with bands from another reading
pt = main.PassTracker(); out = []
for k in range(12): out += pt.update(t + k, [(55.0, 65.0)] * 4, None, (55.0, 65.0))
out += pt.update(t + 12, [(80.0, 90.0)] * 4, "A", (80.0, 90.0), None, [band(1)] * 4)
out += pt.update(t + 13, [(86.0, 99.0)] * 4, "A", (86.0, 99.0), None, [None] * 4)
for k in range(14, 24): out += pt.update(t + k, [(55.0, 65.0)] * 4, None, (55.0, 65.0))
out += [x for x in [pt.flush()] if x]
assert "bands_at_max_dba" not in out[0] and "bands_at_max_dbc" not in out[0], out[0]
print("passes: bands follow the reading of each peak; absent bands leave the row unchanged")

# --- sensor model and bands mode in the alive message --------------------------------------------------------------------
main.state.sensor_model = None
assert main.bands_mode() is None, "unknown until a sensor has been opened"
s, bus = opened(version=0xAD, on=True)
assert main.state.sensor_model == "Oct" and main.bands_mode() == "peaks"
main.OCT_SERIES = True
assert main.bands_mode() == "series"
main.OCT_SERIES = False
s, bus = opened(version=0xAD, on=False)
assert main.state.sensor_model == "Oct" and main.bands_mode() == "off"       # an Oct with OCT_BANDS=0 records no bands
s, bus = opened(version=0xA0, on=True)
assert main.state.sensor_model == "legacy" and main.bands_mode() == "off"    # a legacy sensor never does
s, bus = opened(version=0x55, on=True)
assert main.state.sensor_model == "unknown 0x55" and main.bands_mode() == "off"
s, bus = opened(version=0xAD, on=True)                                        # a swapped-in Oct is noticed at the next open
assert main.state.sensor_model == "Oct"
hw = main.HealthWatch(); hw.sample(); rep = hw.report()
assert rep["sensor_model"] == "Oct" and rep["bands_mode"] == "peaks", rep
print("alive message: sensor model and bands mode follow the VERSION register on every open")

# --- the row is stored and uploaded as is (JSON) ---------------------------------------------------------------------------
import json
assert json.loads(json.dumps(r, separators=(",", ":")))["bands_at_max_dba"] == band(2)
print("OK")
