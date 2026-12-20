"""PASS_FLOOR_NIGHT_DBA / _DBC: off by default (the floors are the same at every hour); when set, the pass floors are the night ones from
PASS_NIGHT_START_HOUR to PASS_NIGHT_END_HOUR local time (22 to 6 by default, across midnight) and the day ones otherwise, decided for each
second from its own time; a scale with no night floor keeps its day floor; a pass opens at night for a sound the day floor ignores."""
from datetime import datetime
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("import main, siren_detector as sdm")[0])
import main

assert main.PASS_FLOOR_NIGHT_DBA is None and main.PASS_FLOOR_NIGHT_DBC is None, "off unless .env sets it"
assert (main.PASS_NIGHT_START_HOUR, main.PASS_NIGHT_END_HOUR) == (22, 6)
def at(h, m=0, day=19):
    return datetime(2026, 12, day, h, m, tzinfo=main.STATION_TZ).timestamp()
main.PASS_FLOOR_DBA, main.PASS_FLOOR_DBC = 75.0, 85.0

# 1. off: the same floors at every hour
for h in range(24):
    assert main.pass_floors(at(h)) == (75.0, 85.0)
assert main.pass_level(65.0, 70.0, 0.0, at(23)) is False

# 2. on (dBA only): 62 from 22:00 up to, not including, 06:00; the dBC floor stays 85
main.PASS_FLOOR_NIGHT_DBA = 62.0
for h, m, want in ((21, 59, 75.0), (22, 0, 62.0), (23, 30, 62.0), (0, 0, 62.0), (3, 0, 62.0), (5, 59, 62.0), (6, 0, 75.0), (12, 0, 75.0)):
    assert main.pass_floors(at(h, m)) == (want, 85.0), (h, m, main.pass_floors(at(h, m)))
assert main.pass_level(65.0, 70.0, 0.0, at(23)) is True and main.pass_level(65.0, 70.0, 0.0, at(12)) is False
assert main.pass_level(58.0, 60.0, 5.0, at(23)) is True, "the hysteresis margin is taken off the night floor"
assert main.pass_level(58.0, 60.0, 0.0, at(23)) is False

# 3. both night floors set; a scale with none keeps its day floor
main.PASS_FLOOR_NIGHT_DBC = 80.0
assert main.pass_floors(at(2)) == (62.0, 80.0) and main.pass_floors(at(14)) == (75.0, 85.0)
main.PASS_FLOOR_NIGHT_DBA = None
assert main.pass_floors(at(2)) == (75.0, 80.0)
main.PASS_FLOOR_NIGHT_DBC = None
main.PASS_FLOOR_NIGHT_DBA = 62.0

# 4. other hours: a night that does not cross midnight, and equal hours (no night at all)
main.PASS_NIGHT_START_HOUR, main.PASS_NIGHT_END_HOUR = 1, 5
assert main.pass_floors(at(0, 30))[0] == 75.0 and main.pass_floors(at(1))[0] == 62.0 and main.pass_floors(at(4, 59))[0] == 62.0 and main.pass_floors(at(5))[0] == 75.0
main.PASS_NIGHT_START_HOUR, main.PASS_NIGHT_END_HOUR = 22, 22
assert all(main.pass_floors(at(h))[0] == 75.0 for h in range(24))
main.PASS_NIGHT_START_HOUR, main.PASS_NIGHT_END_HOUR = 22, 6

# 5. the pass tracker decides each second by its own time: a 66 dBA sound opens a pass at 23:00 and not at noon
def run(epoch0):
    pt = main.PassTracker()
    out = []
    for k in range(12):
        out += pt.update(epoch0 + k, [(50.0, 60.0)] * 4, None, (50.0, 60.0))
    for k in range(12, 16):
        out += pt.update(epoch0 + k, [(66.0, 70.0)] * 4, None, (66.0, 70.0))
    for k in range(16, 30):
        out += pt.update(epoch0 + k, [(50.0, 60.0)] * 4, None, (50.0, 60.0))
    out += [x for x in [pt.flush()] if x]
    return out
assert len(run(at(23))) == 1, "night: a pass"
assert len(run(at(12))) == 0, "day: none"
main.PASS_FLOOR_NIGHT_DBA = None
assert len(run(at(23))) == 0, "off: none at night either"
print("night pass floor: off by default; 22:00-06:00 local only; each scale falls back to its day floor; passes open by the second's own time")
