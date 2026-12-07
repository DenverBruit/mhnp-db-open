import sys, types, os, tempfile, pathlib, json, time, threading, subprocess
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("def make_result")[0])      # loads main with the same stubs
HDR = open("/MHNP/tests/pi/test_capture_main.py").read().split("import main, siren_detector as sdm")[0]

main.DIST_FILE = pathlib.Path(tempfile.mkdtemp()) / "station_distance.json"
d = main.distance
lim = lambda: (main.DECIBEL_THRESHOLD, main.LF_FLOOR_DB, main.PASS_FLOOR_DBA, main.PASS_FLOOR_DBC)

# 0. nothing known: the limits as configured
assert d.distance_ft is None and lim() == (85.0, 85.0, 75.0, 85.0), lim()
assert main.classify_event(84, 88) is None and main.classify_event(85, 88) == "A"

# 1. the offset itself
cases = {50: 0.0, 60: 1.6, 75: 3.5, 100: 6.0, 40: -1.9, 35: -3.1, 25: -6.0, 24.9: 0.0, 100.1: 0.0, 500: 0.0, 5: 0.0, None: 0.0, "x": 0.0}
for dist, want in cases.items():
    assert main.distance_offset_db(dist) == want, (dist, main.distance_offset_db(dist), want)
print("offsets: 60 ft -1.6 dB, 75 ft -3.5, 100 ft -6.0, 40 ft +1.9; nothing outside 25-100 ft or unknown")

# 2. a station row at 60 ft: every limit drops 1.6 dB, the rules follow
d.update_from_station({"id": "meter-01", "sensor_distance_ft": 60})
assert lim() == (83.4, 83.4, 73.4, 83.4), lim()
assert main.classify_event(83.5, 88) == "A" and main.classify_event(83.3, 88) is None
assert main.classify_event(70, 86) == "LF" and main.classify_event(68, 83.5) == "LF" and main.classify_event(68, 83.3) is None
assert main.pass_level(73.5, 0) and not main.pass_level(73.3, 70) and main.pass_level(60, 83.4)
assert json.loads(main.DIST_FILE.read_text()) == {"sensor_distance_ft": 60.0}
print("60 ft: very loud from 83.4 dBA, rumble floor 83.4, passes from 73.4 dBA / 83.4 dBC; saved for reboots")

# 3. the hysteresis still works on top (an open event's limits are 5 dB lower)
assert main.classify_event(79, 82, relax_db=5) == "A" and main.classify_event(78, 82, relax_db=5) is None

# 4. a reboot with no internet: the saved distance applies at start
d2 = main.DistanceTrigger()
assert d2.distance_ft == 60.0 and lim() == (83.4, 83.4, 73.4, 83.4)

# 5. closer than 50 ft: limits go UP
d.update_from_station({"sensor_distance_ft": 40})
assert lim() == (86.9, 86.9, 76.9, 86.9), lim()
assert main.classify_event(86.5, 90) is None and main.classify_event(87, 90) == "A"

# 6. outside 25-100 ft, or unknown, or a row without the column: as configured / unchanged
for dist in (150, 20):
    d.update_from_station({"sensor_distance_ft": dist}); assert lim() == (85.0, 85.0, 75.0, 85.0), (dist, lim())
d.update_from_station({"sensor_distance_ft": 60}); d.update_from_station({"id": "x"}); assert lim()[0] == 83.4   # no column: keep
d.update_from_station({"sensor_distance_ft": None}); assert lim() == (85.0, 85.0, 75.0, 85.0)
d.update_from_station(None); d.update_from_station("junk"); assert lim()[0] == 85.0
print("outside 25-100 ft, unknown or missing: limits as configured")

# 7. back to exactly 50 ft: as before this change
d.update_from_station({"sensor_distance_ft": 50}); assert lim() == (85.0, 85.0, 75.0, 85.0)
print("50 ft (Federal): unchanged, 85 / 85 / 75 / 85")

# 8. .env settings, in fresh processes
def run(env, body):
    e = dict(os.environ); e.update(env)
    code = HDR + "import main, pathlib, tempfile\nmain.DIST_FILE = pathlib.Path(tempfile.mkdtemp()) / 'x.json'\n" + body
    out = subprocess.run([sys.executable, "-c", code], env=e, capture_output=True, text=True, cwd="/MHNP/tmp/t2")
    assert out.returncode == 0, out.stderr[-2000:]
    return out.stdout.strip()
body = ("main.distance.update_from_station({'sensor_distance_ft': 60})\n"
        "print(main.DECIBEL_THRESHOLD, main.LF_FLOOR_DB, main.PASS_FLOOR_DBA, main.PASS_FLOOR_DBC)")
assert run({"DECIBEL_THRESHOLD": "85"}, body) == "85.0 85.0 73.4 83.4"          # event limits pinned, pass floors still follow
assert run({"LF_FLOOR_DB": "88"}, body) == "85.0 88.0 73.4 83.4"                # pinning either event limit pins both
assert run({"PASS_FLOOR_DBA": "70"}, body) == "83.4 83.4 70.0 85.0"             # pass floors pinned together
assert run({"DISTANCE_ADJUST": "0"}, body) == "85.0 85.0 75.0 85.0"             # adjustment off
assert run({}, body) == "83.4 83.4 73.4 83.4"
print(".env: DECIBEL_THRESHOLD/LF_FLOOR_DB pin the event limits, PASS_FLOOR_* the pass floors, DISTANCE_ADJUST=0 turns it off")

# 9. the episode tracker sees the new limits: an 84 dBA pass is an event at 60 ft, not at 50 ft
def events_for(dist):
    d.update_from_station({"sensor_distance_ft": dist})
    tr = main.EpisodeTracker(main.EPISODE_DROP_DB, main.EPISODE_RISE_DB, main.EPISODE_QUIET_SECONDS, main.EPISODE_HYSTERESIS_DB,
                             main.EPISODE_MAX_SECONDS)
    seq = [(60, 66)] * 4 + [(78, 82), (84, 88), (79, 83)] + [(60, 66)] * 6
    out = []
    for i, (a, c) in enumerate(seq):
        out += tr.update(f"t{i}", 1000.0 + i, a, c, main.classify_event(a, c))
    f = tr.flush()
    return out + ([f] if f else [])
assert len(events_for(60)) == 1 and events_for(50) == []
d.update_from_station({"sensor_distance_ft": 50})
print("episode tracker: an 84 dBA pass is one event at 60 ft and none at 50 ft")
print("ALL DISTANCE TESTS PASSED")
