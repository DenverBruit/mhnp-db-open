"""AUDIO_PASS_CAPTURE: off by default and then the pass tracker never asks for audio; on, a pass keeps the audio that ended at its loudest-dBC
reading, hands it (never inside the pass row) to the capture function when the pass closes, and the capture writes ONE line of numbers per pass
to a local file: the pass's own levels beside the low-frequency fingerprint (2 Hz spectrum 20-250 Hz, strongest-line track, level tracks), and
nothing from the sound model (no embedding numbers, no raw audio). The file stops at its cap, and a slow capture thread drops passes without
blocking."""
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("import main, siren_detector as sdm")[0])
import main, siren_detector as sdm

assert main.AUDIO_PASS_CAPTURE is False and main.pass_tracker.capture is None, "off unless .env turns it on"

RATE = 16000
def audio_for(hz, secs=3.0, seed=1):
    rng = np.random.default_rng(seed); t = np.arange(int(RATE * secs)) / RATE
    return (0.3 * np.sin(2 * np.pi * hz * t) + 0.15 * np.sin(2 * np.pi * 2 * hz * t) + 0.01 * rng.standard_normal(len(t))).astype(np.float32)
A80 = audio_for(80.0)

def feed_pass(tr, snapshot, t0=1_800_000_000.0):
    """a made-up pass: loud for 8 s with the dBC peak at second 4, then 4 quiet seconds so it closes. Returns (closed rows, peak epoch)."""
    closed, peak_epoch = [], None
    for i in range(12):
        dba, dbc = (80.0, 82.0 + (10.0 - abs(i - 4) * 2)) if i < 8 else (45.0, 50.0)
        if i == 4: peak_epoch = t0 + i
        closed += tr.update(t0 + i, [(dba, dbc)] * 4, None, (dba, dbc), None, None, None, snapshot)
    return closed, peak_epoch

def new_tracker():
    return main.PassTracker(main.EPISODE_DROP_DB, main.EPISODE_RISE_DB, main.EPISODE_QUIET_SECONDS, main.EPISODE_HYSTERESIS_DB, main.EPISODE_MAX_SECONDS)

# ---- off: the snapshot is never taken ----------------------------------------------------------------------------------------
def boom(epoch): raise AssertionError("snapshot taken while capture is off")
tr = new_tracker(); rows, _ = feed_pass(tr, boom)
assert len(rows) == 1 and tr.audio_c is None

# ---- on: audio taken at the pass's loudest dBC reading, handed over at close, never inside the row -------------------------------
seen, got = [], []
def snap(epoch): seen.append(epoch); return A80 if epoch == 1_800_000_004.0 else audio_for(300.0, seed=int(epoch) % 97)
tr = new_tracker(); tr.capture = lambda row, audio: got.append((row, audio))
rows, peak_epoch = feed_pass(tr, snap)
assert len(rows) == 1 and len(got) == 1, (len(rows), len(got))
row, audio = got[0]
assert audio is A80, "the audio kept is the one that ended at the loudest-dBC second"
assert peak_epoch in seen and len(seen) <= 6, seen          # taken at the open and at each new dBC peak, not every second
assert "audio" not in row and "_audio" not in row and json.dumps(row)
assert tr.audio_c is None, "cleared after the pass closed"
# a snapshot that fails or returns nothing loses nothing: the pass still closes, nothing is captured
got.clear(); tr = new_tracker(); tr.capture = lambda r, a: got.append(r)
def bad(epoch): raise OSError("no audio")
rows, _ = feed_pass(tr, bad); assert len(rows) == 1 and not got
tr = new_tracker(); tr.capture = lambda r, a: got.append(r)
rows, _ = feed_pass(tr, lambda e: None); assert len(rows) == 1 and not got
# a capture function that raises loses nothing either
def explode(r, a): raise RuntimeError("x")
tr = new_tracker(); tr.capture = explode; rows, _ = feed_pass(tr, lambda e: A80); assert len(rows) == 1

# ---- the line written: numbers only -----------------------------------------------------------------------------------------------
tmp = pathlib.Path(tempfile.mkdtemp())
main.state.station_id = "bench-zero"
main.AUDIO_PASS_CAPTURE_FILE = tmp / "pass_sound.jsonl"
main.AUDIO_PASS_CAPTURE_MAX = 2
assert main.write_pass_sound(row := dict(rows[0]), A80) is True
lines = main.AUDIO_PASS_CAPTURE_FILE.read_text().splitlines(); assert len(lines) == 1
rec = json.loads(lines[0])
assert rec["station_id"] == "bench-zero" and rec["start_at"] == row["start_at"] and rec["peak_at"] == row["peak_at"]
assert rec["max_dbc"] == row["max_dbc"] and rec["dba_at_max_dbc"] == row["dba_at_max_dbc"] and rec["is_event"] == row["is_event"]
lf = rec["lowfreq"]
assert 78.0 <= lf["lf_peak_hz"] <= 82.0 and lf["lf_peak_prom_db"] > 10, (lf["lf_peak_hz"], lf["lf_peak_prom_db"])   # the made-up 80 Hz tone
assert len(lf["lf_db"]) == 115 and len(lf["third_db"]) == 27 and set(lf["track_db"]) == {"lf", "mid", "hi", "hop_s"} and lf["peak_hz_track"]
txt = lines[0]
for banned in ("features", "scales", "embedding", "peak_scores", "audio_group", "labels"):
    assert banned not in rec and f'"{banned}"' not in txt, banned
assert len(txt) < 12000, len(txt)   # a few KB a pass, not audio

# ---- pulsing: how the loudness flutters (2-125 Hz), in the same line, numbers only ------------------------------------------------
pu = rec["pulsing"]
assert set(pu) == {"seconds", "edges_hz", "lf", "mid", "hi"} and len(pu["lf"]["depth_db"]) == len(pu["edges_hz"]) - 1 == 6
assert len(json.dumps(pu)) < 600
T3 = np.arange(3 * RATE) / RATE; NOISE = 0.1 * np.random.default_rng(3).standard_normal(len(T3))
f32 = lambda x: np.asarray(x, dtype=np.float32)
plain = sdm.pulsing(f32(NOISE)); beat = sdm.pulsing(f32(NOISE * (1 + 0.5 * np.sin(2 * np.pi * 17 * T3))))
for k in ("mid", "hi"):
    assert abs(beat[k]["peak_hz"] - 17) <= 0.5 and beat[k]["prom_db"] > 18, (k, beat[k])                # finds the 17-a-second pulse
    assert abs(beat[k]["depth_db"][3] - 20 * np.log10(0.5 / np.sqrt(2))) < 1.0, (k, beat[k])            # and its true depth (16-32 Hz)
    assert plain[k]["prom_db"] < 12 and plain[k]["depth_db"][3] < -20, (k, plain[k])                     # plain noise has no beat
assert max(sdm.pulsing(f32(0.3 * np.sin(2 * np.pi * 70 * T3)))["lf"]["depth_db"]) < -40                  # a steady tone does not pulse
two = sdm.pulsing(f32(0.2 * np.sin(2 * np.pi * 63 * T3) + 0.2 * np.sin(2 * np.pi * 80 * T3)))["lf"]
assert abs(two["peak_hz"] - 17) <= 0.5 and two["depth_db"][3] > -8, two                                  # two tones 17 Hz apart beat
swell = sdm.pulsing(f32(NOISE * 10 ** (12 * (T3 / 3) / 20)))
assert all(abs(a - b) < 2 for a, b in zip(swell["mid"]["depth_db"], plain["mid"]["depth_db"]))           # a car getting closer is not pulsing
assert sdm.pulsing(f32(NOISE[:RATE])) is None and sdm.pulsing(np.zeros(3 * RATE, dtype=np.float32))["mid"] is None   # too short; silence
assert "pulsing" not in sdm.low_frequency_fingerprint(A80), "the uploaded event samples (AUDIO_CAPTURE) are unchanged"
_p = sdm.pulsing; del sdm.pulsing                                                                         # an older siren_detector.py: still captured
assert main.build_pass_sound(dict(row), A80, "bench-zero")["pulsing"] is None
sdm.pulsing = _p
# too little audio: nothing written
assert main.write_pass_sound(dict(row), A80[:1000]) is False
# the cap: a second line is fine, the third is refused
assert main.write_pass_sound(dict(row), A80) is True and main.write_pass_sound(dict(row), A80) is False
assert len(main.AUDIO_PASS_CAPTURE_FILE.read_text().splitlines()) == 2

# ---- the hand-over never blocks ------------------------------------------------------------------------------------------------------
for _ in range(main.pass_sound_queue.maxsize): main.pass_sound_queue.put_nowait(({}, None))
main.capture_pass_sound(dict(row), A80)       # full: dropped quietly
assert main.pass_sound_queue.qsize() == main.pass_sound_queue.maxsize
print("PASS pass sound capture")
