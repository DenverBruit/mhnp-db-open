"""dBZ (unweighted): read in the same I2C read as dBA/dBC, never fails a reading, gets the dBC calibration offset, summarized in
the minute rows and the passes, and dbz.sql stores it (and whats_installed knows the file). dBZ never changes an event or a pass."""
import re, sys
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("import main, siren_detector as sdm")[0])
import main

# --- the sensor read: 6 bytes from 0x10 (LAeq, LCeq, LZeq) ---------------------------------------------------------------
s = main.SoundSensor(1, 0x48)
calls = []
class Bus:
    def __init__(self, raw): self.raw = raw
    def read_i2c_block_data(self, a, r, n): calls.append((r, n)); return self.raw[:n]
s.bus = Bus([85, 5, 92, 10, 101, 50])
assert s.read_fast() == (85.05, 92.1) and s.last_z == 101.5
assert calls[-1] == (main.REG_LAEQ_FAST, 6), calls
s.bus = Bus([85, 5, 92, 10, 0, 0])                    # dBZ not valid yet: the reading still counts, dBZ is just missing
assert s.read_fast() == (85.05, 92.1) and s.last_z is None
s.bus.read_i2c_block_data = lambda a, r, n: [85, 5, 92, 10]   # a fake/older answer with only 4 bytes
assert s.read_fast() == (85.05, 92.1) and s.last_z is None
s.bus = Bus([85, 5, 0, 0, 101, 50])                   # dBC invalid: the reading fails as before
assert s.read_fast() is None
print("sensor: dBZ read with dBA/dBC; a bad dBZ never fails the reading")

# --- calibration: dBZ gets the dBC offset ----------------------------------------------------------------------------------
cal = main.Calibration()
cal.offsets = (-1.4, 0.7)
assert cal.apply_z(100.0) == 100.7 and cal.apply_z(None) is None
cal.offsets = (0.0, 0.0)
assert cal.apply_z(100.0) == 100.0
print("calibration: dBC offset applied to dBZ")

# --- minute summaries ------------------------------------------------------------------------------------------------------
agg = main.MinuteAggregator()
t0 = 1_700_000_040.0   # start of a minute
for k in range(60):
    agg.add(t0 + k, [(60.0, 70.0)] * 4, None, [80.0] * 4 if k < 59 else [100.0, 80.0, 80.0, 80.0])
row = agg.flush()
assert row["n"] == 240 and row["nz"] == 240, row
assert row["lzmax"] == 100.0 and row["lz50"] == 80.0 and row["lz90"] == 80.0
assert 81.4 < row["lzeq"] < 81.6, row["lzeq"]          # one 100 dB quarter-second in 240 at 80: +1.5 dB (energy average)
assert row["laeq"] == 60.0 and row["lceq"] == 70.0      # dBA/dBC unchanged
agg2 = main.MinuteAggregator()
for k in range(60):
    agg2.add(t0 + k, [(60.0, 70.0)] * 4, None)          # no dBZ at all (older sensor): no dBZ keys, nothing else changes
row2 = agg2.flush()
assert not any(k.startswith("lz") or k == "nz" for k in row2), row2
assert {k: v for k, v in row.items() if not (k.startswith("lz") or k == "nz")} == row2
print("minute summaries: LZeq, max, L10/L50/L90; rows without dBZ are exactly as before")

# --- passes ----------------------------------------------------------------------------------------------------------------
def run(with_z, gap_second=None):
    pt = main.PassTracker()
    out = []
    t = 1_700_000_100.0
    for k in range(12):        # 10 quiet seconds, then a pass
        out += pt.update(t + k, [(55.0, 65.0)] * 4, None, (55.0, 65.0), [70.0] * 4 if with_z else None)
    levels = [(80.0, 95.0, 104.0), (86.0, 100.0, 108.0), (78.0, 90.0, 99.0)]
    for i, (a, c, z) in enumerate(levels):
        zs = [z] * 4 if with_z and i != gap_second else None
        out += pt.update(t + 12 + i, [(a, c)] * 4, "A" if a >= 85 else None, (a, c), zs)
    for k in range(5):
        out += pt.update(t + 15 + k, [(55.0, 65.0)] * 4, None, (55.0, 65.0), [70.0] * 4 if with_z else None)
    assert len(out) == 1, out
    return out[0]

p = run(True)
assert p["max_dbz"] == 108.0, p
assert p["lze"] is not None and p["lze"] > 108.0, p    # exposure over several seconds tops the loudest second
p0 = run(False)
assert "max_dbz" not in p0 and "lze" not in p0         # no dBZ: the pass row is exactly as before
assert {k: v for k, v in p.items() if k not in ("max_dbz", "lze")} == p0
p1 = run(True, gap_second=1)                            # one second without dBZ: max from the others, no exposure
assert p1["max_dbz"] == 104.0, p1   # the 108 second had no dBZ
assert "lze" not in p1, p1
print("passes: max_dbz and lze; dBZ never changes when a pass opens, peaks or closes")

# --- the SQL file ---------------------------------------------------------------------------------------------------------
sql = open("/MHNP/src/dbz.sql").read()
for col in ("nz", "lzeq", "lzmax", "lz10", "lz50", "lz90"):
    assert re.search(rf"alter table public\.noise_minute add column if not exists {col}\b", sql), col
for col in ("max_dbz", "lze"):
    assert re.search(rf"alter table public\.noise_passes add column if not exists {col}\b", sql), col
# the upload functions keep every column the earlier versions stored
def insert_cols(src, fn):
    body = src[src.index(f"create or replace function public.{fn}"):]
    m = re.search(r"insert into public\.\w+ as \w+ \(([^)]*)\)", body)
    return {c.strip() for c in m.group(1).split(",")}
rd, ps = open("/MHNP/src/research_data.sql").read(), open("/MHNP/src/passes.sql").read()
assert insert_cols(rd, "device_push_minutes") | {"nz", "lzeq", "lzmax", "lz10", "lz50", "lz90"} == insert_cols(sql, "device_push_minutes")
assert insert_cols(ps, "device_push_passes") | {"max_dbz", "lze"} == insert_cols(sql, "device_push_passes")
for fn in ("device_push_minutes", "device_push_passes"):
    assert f"revoke all on function public.{fn}(text, jsonb) from public" in sql
    assert f"grant execute on function public.{fn}(text, jsonb) to anon, authenticated, service_role" in sql
assert "dbz.sql" in open("/MHNP/src/whats_installed.sql").read()
print("dbz.sql: new columns, upload functions keep every earlier column, same grants, listed in whats_installed")
