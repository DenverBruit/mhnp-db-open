# local_feed.py (Dec 11 2026): the small read-only feed a person spotting beside the meter reads over the home network, so an
# event shows the moment it closes instead of 15+ seconds later through the database. Runs the REAL sensor_loop on virtual time
# with the feed attached (the same scripted evening as test_episode_loop), then the REAL http server on a free local port.
import sys, types, os, tempfile, pathlib, json, time as _time, threading, sqlite3, queue, socket, urllib.request, urllib.error
from datetime import datetime, timedelta, timezone
import numpy as np
head = open("/MHNP/tests/pi/test_episode_loop.py").read().split("ev, beats, gate = run_loop(")[0]
exec(head)                                                       # main (stubbed) and run_loop() on virtual time
sys.path.insert(0, "/MHNP/src")
import local_feed as lf

assert main.LOCAL_FEED_PORT == 0 and main.local_feed is None, "off unless LOCAL_FEED_PORT is set"

# ---- the real sensor loop with the feed attached
feed = lf.LocalFeed()
opens, readings = [], []
orig_open, orig_read = feed.set_open, feed.set_reading
feed.set_open = lambda *a, **k: (opens.append(a), orig_open(*a, **k))[1]
feed.set_reading = lambda *a, **k: (readings.append(a), orig_read(*a, **k))[1]
main.local_feed = feed
ev, beats, gate = run_loop(SCRIPT, "episode")
main.local_feed = None
snap = feed.snapshot("meter-01")
assert [e["ts"] for e in snap["events"]] == [e["ts"] for e in ev] and len(ev) == 5, "every closed event reaches the feed, with the database row's timestamp"
assert all(e["seq"] == i + 1 for i, e in enumerate(snap["events"])), "events are numbered in order"
assert snap["events"][0]["cls"] == ev[0]["cls"] and snap["events"][0]["dbc"] == round(ev[0]["dbc"], 2) and snap["events"][0]["siren"] is False
in_progress = [a for a in opens if a and a[0] is not None]
assert in_progress and all(a[1] in ("A", "A_LF", "LF") for a in in_progress), "an event in progress is announced while it is open"
assert opens[-1] == (None,), "and cleared once it closes"
assert len(readings) >= len(SCRIPT) - 1 and snap["latest"] and snap["latest"]["ts"].startswith("2026-10-03T20:"), "a reading every second"
assert snap["station"] == "meter-01" and snap["open"] is None and snap["now_ms"] > 0
feed.mark_siren(ev[1]["ts"]); s2 = feed.snapshot(None)
assert s2["events"][1]["siren"] is True and s2["events"][0]["siren"] is False, "the siren check, finished later, marks only its own event"
print("loop: %d events, %d readings, %d in-progress updates" % (len(snap["events"]), len(readings), len(in_progress)))

# the cooldown mode (no tracker) still feeds closed events and never claims one is in progress
f2 = lf.LocalFeed(); main.local_feed = f2
ev_c, _, _ = run_loop(SCRIPT, "cooldown"); main.local_feed = None
assert len(f2.snapshot("x")["events"]) == len(ev_c) and f2.snapshot("x")["open"] is None
f3 = lf.LocalFeed()
for i in range(lf.MAX_EVENTS + 25): f3.add_event(f"2026-10-03T20:00:{i % 60:02d}.000+00:00", 90, 95, "A")
assert len(f3.snapshot(None)["events"]) == lf.MAX_EVENTS and f3.snapshot(None)["events"][-1]["seq"] == lf.MAX_EVENTS + 25, "old events fall off, newest kept"

# ---- near misses (Dec 27 2026): passes the rules did not count but that reached the dBC floor with a bass gap of 10+ dB, for the spotter page
row = lambda **kw: {**dict(is_event=False, max_dba=76.0, max_dbc=88.0, dba_at_max_dbc=75.0, peak_at="2026-10-03T20:00:10.000+00:00"), **kw}
cases = [("gap 13 at 88 dBC", row(), True), ("gap exactly 10 at exactly the 85 dBC floor", row(max_dbc=85.0, dba_at_max_dbc=75.0), True),
         ("gap 15.0 that just missed the rumble rule", row(max_dbc=89.5, dba_at_max_dbc=74.5), True), ("gap 9.9", row(max_dbc=88.0, dba_at_max_dbc=78.1), False),
         ("gap 12 but only 84.9 dBC", row(max_dbc=84.9, dba_at_max_dbc=72.9), False), ("a pass the rules counted", row(is_event=True), False),
         ("no dBA read with the dBC peak", row(dba_at_max_dbc=None), False), ("no pass", None, False)]
for name, r, want in cases:
    assert main.is_near_miss(r) is want, (name, r, main.is_near_miss(r))
assert main.NEAR_MISS_GAP_DB == 10.0
f4 = lf.LocalFeed(); assert f4.snapshot(None)["near_misses"] == [], "no near misses yet: an empty list, not a missing key"
f4.add_near_miss("2026-10-03T20:00:10.000+00:00", 74.64, 88.23); f4.add_near_miss("2026-10-03T20:01:10.000+00:00", 75.0, 89.0)
n4 = f4.snapshot(None)["near_misses"]
assert [n["seq"] for n in n4] == [1, 2] and n4[0] == {"seq": 1, "ts": "2026-10-03T20:00:10.000+00:00", "dba": 74.64, "dbc": 88.23}, n4
assert f4.snapshot(None)["events"] == [], "a near miss is not an event"
f5 = lf.LocalFeed()
for i in range(lf.MAX_EVENTS + 25): f5.add_near_miss(f"2026-10-03T20:00:{i % 60:02d}.000+00:00", 75, 88)
assert len(f5.snapshot(None)["near_misses"]) == lf.MAX_EVENTS and f5.snapshot(None)["near_misses"][-1]["seq"] == lf.MAX_EVENTS + 25, "old near misses fall off, newest kept"
# the real sensor loop and pass tracker: a vehicle at 88 dBC / 75 dBA (gap 13) closes as a pass the rules did not count
f6 = lf.LocalFeed(); main.local_feed = f6
ev6, _, _ = run_loop([Q] * 6 + vehicle(peak_c=88, peak_a=75) + [Q] * 8 + vehicle(peak_c=94, peak_a=73) + [Q] * 8 + vehicle(peak_c=90, peak_a=82) + [Q] * 8, "episode")
main.local_feed = None
n6 = f6.snapshot("m")["near_misses"]
assert len(ev6) == 1 and ev6[0]["cls"] == "LF", [(e["cls"], e["dba"], e["dbc"]) for e in ev6]
assert len(n6) == 1 and n6[0]["dbc"] == 88.0 and n6[0]["dba"] == 75.0 and n6[0]["ts"].startswith("2026-10-03T20:00:1"), n6
assert [e["dbc"] for e in f6.snapshot("m")["events"]] == [round(ev6[0]["dbc"], 2)], "the counted vehicle is an event only; the gap-8 vehicle is neither"
print("near misses: truth table, feed, trimming, and the real loop (1 near miss, 1 event, 1 neither)")

# ---- who may ask
ok_addr = ["192.168.1.20", "10.0.0.7", "172.16.4.4", "127.0.0.1", "169.254.3.3", "::1", "fe80::1%wlan0", "::ffff:192.168.1.20"]
bad_addr = ["8.8.8.8", "93.184.216.34", "2001:4860:4860::8888", "::ffff:8.8.8.8", "", "not-an-address"]
assert all(lf.private_address(a) for a in ok_addr), [a for a in ok_addr if not lf.private_address(a)]
assert not any(lf.private_address(a) for a in bad_addr), [a for a in bad_addr if lf.private_address(a)]

# ---- the real server
def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p
tmpd = pathlib.Path(tempfile.mkdtemp()); page = tmpd / "spotter.html"; page.write_text("<!DOCTYPE html><title>spot</title>", encoding="utf-8")
port = free_port()
assert lf.start(feed, port, lambda: "meter-01", page, bind="127.0.0.1") is True
def get(path, method="GET"):
    req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method)
    try:
        with urllib.request.urlopen(req, timeout=5) as r: return r.status, dict(r.headers), r.read()
    except urllib.error.HTTPError as e: return e.code, dict(e.headers), e.read()
st, hd, body = get("/live"); d = json.loads(body)
assert st == 200 and hd["Content-Type"] == "application/json" and hd["Cache-Control"] == "no-store" and hd["X-Content-Type-Options"] == "nosniff"
assert d["station"] == "meter-01" and len(d["events"]) == 5 and d["latest"] and "open" in d and d["near_misses"] == [], d
st, hd, body = get("/live?x=1"); assert st == 200, "a query string is ignored"
st, hd, body = get("/"); assert st == 200 and hd["Content-Type"].startswith("text/html") and body == page.read_bytes()
st, _, body = get("/spotter.html"); assert st == 200 and body == page.read_bytes()
assert get("/etc/passwd")[0] == 404 and get("/../main.py")[0] == 404 and get("/.env")[0] == 404 and get("/live/")[0] == 404, "only the two paths exist"
assert get("/live", method="POST")[0] in (501, 405), "read-only: other methods are refused"
page.unlink(); assert get("/")[0] == 404, "no page file: a plain 404, no crash"
assert lf.start(lf.LocalFeed(), port, lambda: None, page, bind="127.0.0.1") is False, "a port already in use is logged and the meter carries on"
real = lf.private_address; lf.private_address = lambda a: False
try:
    assert get("/live")[0] == 403 and get("/")[0] == 403, "a non-private address is refused"
finally:
    lf.private_address = real
assert get("/live")[0] == 200
print("server: /live, the page, 404s, 403 for public addresses, port-in-use all behave")
print("ok")
