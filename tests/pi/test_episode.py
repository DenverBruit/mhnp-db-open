import sys, types, os, tempfile, pathlib, json, time, threading, random
import numpy as np
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("def make_result")[0])      # loads main with the same stubs
T = main.EpisodeTracker
def mk(**kw): return T(**kw)
def feed(tr, seq, t0=1000.0, snapshot=None, flush=True):
    """seq: (dba, dbc) per second. cls is what the real rules say. Returns every episode closed."""
    out = []
    for i, (a, c) in enumerate(seq):
        cls = main.classify_event(a, c)
        out += tr.update(f"t{i}", t0 + i, a, c, cls, snapshot)
    if flush:
        f = tr.flush()
        if f: out.append(f)
    return out
Q = (60, 66)                      # ordinary traffic, not an event
def vehicle(peak_c=94, peak_a=73, width=3):               # a deep-rumble pass: rises, peaks, falls (dBA/dBC per second)
    up = [(peak_a - 3 * (width - i), peak_c - 4 * (width - i)) for i in range(width)]
    return up + [(peak_a, peak_c)] + [(peak_a - 3 * (i + 1), peak_c - 4 * (i + 1)) for i in range(width)]
assert main.EVENT_MODE == "episode", "episode mode is the default"
assert main.classify_event(70, 90) == "LF" and main.classify_event(70, 90, relax_db=5) == "LF" and main.classify_event(70, 82) is None and main.classify_event(70, 82, relax_db=5) is None
assert main.classify_event(70, 86) == "LF" and main.classify_event(70, 82, 5) is None and main.classify_event(78, 94, 0) == "LF" and main.classify_event(84, 88) is None and main.classify_event(84, 88, 5) == "A"
print("classify_event: unchanged by default; relax_db lowers only the level limits")

# 1. nothing happens when nothing is loud, and no audio is fetched for it
calls = []; eps = feed(mk(), [Q] * 60, snapshot=lambda e: calls.append(e)); assert eps == [] and calls == []
# 2. one vehicle -> one event; the peak second; duration; closes after the quiet seconds
seq = [Q] * 5 + vehicle() + [Q] * 6
eps = feed(mk(), seq); assert len(eps) == 1, eps
e = eps[0]; assert (e["dba"], e["dbc"], e["cls"]) == (73, 94, "LF") and e["ts"] == "t8" and e["epoch"] == 1008.0 and e["reason"] == "quiet"
assert 4 <= e["duration"] <= 8, e["duration"]
print("one vehicle: one event at its peak second (%s, %.0f dBA / %.0f dBC), %.0f s long" % (e["cls"], e["dba"], e["dbc"], e["duration"]))
# 3. a sustained sound (siren/idle/music) is ONE event, however long, up to the cap
rng = random.Random(1); siren = [(86 + rng.uniform(-1.5, 1.5), 90 + rng.uniform(-1.5, 1.5)) for _ in range(25)]
eps = feed(mk(), [Q] * 3 + siren + [Q] * 5); assert len(eps) == 1 and 24 <= eps[0]["duration"] <= 26 and eps[0]["cls"] in ("A", "A_LF"), eps
eps = feed(mk(), siren * 1 + [Q] * 4); assert len(eps) == 1
long = [(86 + rng.uniform(-1, 1), 91 + rng.uniform(-1, 1)) for _ in range(70)]; eps = feed(mk(), long + [Q] * 4)
assert [round(x["duration"]) for x in eps] == [30, 30, 10] and [x["reason"] for x in eps] == ["max_length", "max_length", "quiet"], [(x["duration"], x["reason"]) for x in eps]
print("sustained sound: a 25 s siren is 1 event (the old logic gave 5); 70 s becomes 30 + 30 + 10 s events")
# 4. vehicles separated by a dip are separate events; a shallow dip is not
two = vehicle() + [(66, 85)] * 2 + vehicle(peak_c=96)          # dip to dBC 85 (still above the relaxed limit) then a new, louder pass
v = feed(mk(), [Q] * 3 + two + [Q] * 5); assert len(v) == 2 and v[0]["reason"] == "split" and v[1]["reason"] == "quiet" and v[0]["dbc"] == 94 and v[1]["dbc"] == 96, v
shallow = vehicle(peak_c=94) ; shallow = shallow[:5] + [(72, 91), (73, 93), (73, 92)] + shallow[5:]
assert len(feed(mk(), [Q] * 3 + [(70, 90), (72, 93), (73, 94), (72, 91), (73, 93), (73, 92), (72, 91), (70, 88)] + [Q] * 5)) == 1, "a 3 dB wobble is not a second vehicle"
three = vehicle() + [(60, 80)] * 1 + vehicle(peak_c=92) + [(60, 80)] * 1 + vehicle(peak_c=95)
v3 = feed(mk(), [Q] * 3 + three + [Q] * 5); assert len(v3) == 3 and [x["dbc"] for x in v3] == [94, 92, 95], v3
print("separate vehicles: a dip of 6+ dB then a rise of 6+ dB splits (3 passes -> 3 events); a 3 dB wobble stays one event")
# 5. a brief flicker around the rule (a one-second dip in the difference) does not end or split an event
fl = [(70, 90), (72, 93), (73, 94), (76, 89), (73, 94), (72, 93), (70, 90)]       # (76, 89) has a 13 dB difference: not an event for one second
v = feed(mk(), [Q] * 3 + fl + [Q] * 5); assert len(v) == 1, v
print("flicker: one second just under the rule neither ends nor splits the event")
# 6. hysteresis: levels a little under the limits keep an open event open; the event still ends after 3 quiet seconds
hy = [(86, 90), (86, 91), (82, 86), (81, 86), (82, 87), (86, 91), (84, 89)]       # 82-84 dBA is under the 85 limit but above the relaxed 80
v = feed(mk(), [Q] * 3 + hy + [Q] * 5); assert len(v) == 1 and v[0]["cls"] == "A", v
end = feed(mk(), [Q] * 3 + [(87, 92), (88, 93), (60, 70), (60, 70), (60, 70), (87, 92), (88, 93)] + [Q] * 4); assert len(end) == 2 and end[0]["reason"] == "quiet", end
print("hysteresis: a dip to 81-82 dBA keeps an 85 dBA event open; three quiet seconds end it")
# 7. severity: an event with a dBA exceedance is reported as that, even if a louder deep rumble came too
mix = [(72, 99), (73, 100), (88, 93), (72, 98), (70, 95)]
v = feed(mk(), [Q] * 3 + mix + [Q] * 5); assert len(v) == 1 and v[0]["cls"] == "A" and (v[0]["dba"], v[0]["dbc"]) == (88, 93), v
mix2 = [(72, 99), (88, 105), (87, 100), (70, 95)]; v = feed(mk(), [Q] * 3 + mix2 + [Q] * 5); assert v[0]["cls"] == "A_LF" and (v[0]["dba"], v[0]["dbc"]) == (88, 105), v
print("severity: A_LF beats A beats LF; the record's two levels always come from the same second")
# 8. the audio snapshot is taken at the best second, and only when the best changes
snaps = []; snap = lambda e: (snaps.append(e), f"audio@{e}")[1]
v = feed(mk(), [Q] * 3 + vehicle() + [Q] * 5, snapshot=snap); assert v[0]["audio"] == f"audio@{v[0]['epoch']}" and v[0]["epoch"] in snaps
assert len(snaps) <= 6 and snaps == sorted(snaps), snaps
def boom(e): raise RuntimeError("mic gone")
v = feed(mk(), [Q] * 3 + vehicle() + [Q] * 5, snapshot=boom); assert len(v) == 1 and v[0]["audio"] is None, "a failing snapshot never loses the event"
print("audio: one snapshot per new best second (%d for this pass), kept with the event; a failure only costs the audio" % len(snaps))
# 9. dropouts and shutdown
tr = mk(); out = []
for i, (a, c) in enumerate([(73, 94)] * 4): out += tr.update(f"t{i}", 1000.0 + i, a, c, "LF")
out += tr.update("late", 1020.0, 60, 66, None); assert len(out) == 1 and out[0]["reason"] == "gap", out
tr = mk(); [tr.update(f"t{i}", 1000.0 + i, 73, 94, "LF") for i in range(4)]; f = tr.flush(); assert f and f["reason"] == "flush" and tr.flush() is None and not tr.active
print("dropouts and shutdown: a 20 s gap closes the open event; flush() returns it once")
# 10. a new event can start the same second the old one closes (split / max length), and nothing is lost or counted twice
seqs = [Q] * 2 + vehicle() + [(66, 85)] * 2 + vehicle(peak_c=96) + [(66, 85)] * 2 + vehicle(peak_c=91) + [Q] * 5
v = feed(mk(), seqs); assert len(v) == 3 and len({x["epoch"] for x in v}) == 3 and sum(x["windows"] for x in v) >= 12, v
# a very noisy random stream never breaks the invariants
rng = random.Random(7)
for trial in range(300):
    tr = mk(); n = 0; last_end = -1
    for i in range(rng.randint(20, 200)):
        a = rng.choice([55, 62, 68, 72, 78, 84, 86, 90]) + rng.uniform(-2, 2); c = a + rng.choice([0, 3, 8, 14, 18, 22])
        cls = main.classify_event(a, c)
        for e in tr.update(f"t{i}", 5000.0 + i, a, c, cls):
            assert e["cls"] in ("A", "A_LF", "LF") and e["duration"] >= 1 and e["duration"] <= main.EPISODE_MAX_SECONDS + 1 and e["windows"] >= 1
            assert main.classify_event(e["dba"], e["dbc"]) == e["cls"], "the record's levels are one real second that met the rules"
            n += 1
    f = tr.flush(); assert f is None or main.classify_event(f["dba"], f["dbc"]) == f["cls"]
print("300 random streams: every record is one real second that met the rules, lasts 1 to 31 s, and never mixes levels")

# ---------------- rollback: EVENT_MODE=cooldown reproduces the previous behaviour exactly
def old_logic(steps, cooldown=5.0, heartbeat=5.0):
    last_alert = last_hb = float("-inf"); out = []
    for ts, epoch, a, c, cls, mono in steps:
        ev = beat = False
        if cls:
            if mono - last_alert >= cooldown: last_alert = last_hb = mono; ev = True
        elif mono - last_hb >= heartbeat: last_hb = mono; beat = True
        out.append((ev, beat))
    return out
rng = random.Random(3); steps = []; t = 0.0
for i in range(20000):
    t += rng.choice([1.0, 1.0, 1.0, 1.02, 0.98, 3.0]); a = rng.choice([55, 60, 66, 72, 86, 90]); c = a + rng.choice([0, 5, 12, 18])
    steps.append((f"t{i}", 5000 + t, a, c, main.classify_event(a, c), t))
gate = main.CooldownGate(5.0, 5.0); got = []
for ts, epoch, a, c, cls, mono in steps:
    evs, beat = gate.step(ts, epoch, a, c, cls, mono); got.append((bool(evs), beat))
    if evs: assert evs[0] == {"ts": ts, "epoch": epoch, "dba": a, "dbc": c, "cls": cls}
assert got == old_logic(steps), "cooldown mode is the old logic, step for step"
print("rollback OK: cooldown mode matches the previous code on 20,000 random steps (events, heartbeats and what is logged)")
os.environ["EVENT_MODE"] = "cooldown"; import importlib
assert isinstance(main.make_event_gate(), main.EpisodeGate); main.EVENT_MODE = "cooldown"; assert isinstance(main.make_event_gate(), main.CooldownGate); main.EVENT_MODE = "episode"; del os.environ["EVENT_MODE"]
print("make_event_gate follows EVENT_MODE")

# ---------------- heartbeats in episode mode: only quiet seconds, at the usual spacing, and not right after loud ones
gate = main.EpisodeGate(main.EpisodeTracker(), 5.0); beats = []; evs_all = []
for i in range(120):
    a, c = (73, 94) if 30 <= i < 45 else Q; cls = main.classify_event(a, c)
    evs, beat = gate.step(f"t{i}", 5000.0 + i, a, c, cls, float(i)); evs_all += evs
    if beat: beats.append(i)
assert not any(30 <= b < 45 for b in beats), "no heartbeat rows while the sound is loud"
assert all(b2 - b1 >= 5 for b1, b2 in zip(beats, beats[1:])) and beats[0] <= 5 and min(b for b in beats if b > 44) >= 49, beats
assert len(evs_all) == 1 and gate.flush() == []
print("heartbeats: none during the loud 15 s, 5 s apart otherwise, and not immediately after it")
print("ALL EPISODE LOGIC OK")
