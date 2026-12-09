"""OCT_SERIES=1 (with OCT_BANDS): a pass that is an event keeps EVERY band reading it was fed, each as [quarter-seconds since the pass started, 27
levels], in order, capped at the pass's maximum length; readings without bands add nothing; a split starts a new series at 0; off
by default and then the row is exactly as before (peak bands only, no bands_series key). A pass that is not an event keeps no
series unless OCT_SERIES=all."""
import json
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("import main, siren_detector as sdm")[0])
import main

assert main.OCT_SERIES is False, "OCT_SERIES must be off unless .env turns it on"
def band(tag): return [float(tag)] * 27
T = 1_700_000_100.0

def run(seconds, on=True, cls="A", all_passes=False):
    """seconds: list of (samples, bands-or-None) fed one per second after 12 quiet seconds, then quiet until the pass closes."""
    main.OCT_SERIES = on
    main.OCT_SERIES_ALL = all_passes
    pt = main.PassTracker()
    out = []
    for k in range(12):
        out += pt.update(T + k, [(55.0, 65.0)] * 4, None, (55.0, 65.0))
    for k, (samples, bands) in enumerate(seconds):
        out += pt.update(T + 12 + k, samples, cls, samples[0], None, bands)
    for k in range(len(seconds), len(seconds) + 10):
        out += pt.update(T + 12 + k, [(55.0, 65.0)] * 4, None, (55.0, 65.0))
    out += [x for x in [pt.flush()] if x]
    return out

loud = [(80.0, 90.0), (86.0, 95.0), (82.0, 92.0), (79.0, 100.0)]
# 1. on: every reading kept, in order, offsets in quarter-seconds from the pass start, 28 numbers each, JSON-able
rows = run([(loud, [band(1), band(2), band(3), band(4)]), (loud, [band(5), band(6), band(7), band(8)]),
            (loud, [band(9), band(10), band(11), band(12)])])
assert len(rows) == 1
r = rows[0]
s = r["bands_series"]
assert [x[0] for x in s] == list(range(12)), [x[0] for x in s]
assert all(len(x) == 28 for x in s) and [x[1] for x in s] == [float(i) for i in range(1, 13)], s
assert r["bands_at_max_dba"] == band(2) and r["bands_at_max_dbc"] == band(4)      # the peak bands are unchanged
json.dumps(r)
# 2. readings without bands (None) add nothing, and keep their place in time
rows = run([(loud, [band(1), None, None, band(4)]), (loud, [None] * 4), (loud, [band(9), None, band(11), None])])
s = rows[0]["bands_series"]
assert [x[0] for x in s] == [0, 3, 8, 10], [x[0] for x in s]
# 2b. a pass that is NOT an event (the reading was loud enough to log a pass, not to count as an event) keeps its peak bands and no
# series; OCT_SERIES=all keeps the series of every pass
bandy = [(loud, [band(1), band(2), band(3), band(4)]), (loud, [band(5), band(6), band(7), band(8)])]
rows = run(bandy, cls=None)
assert len(rows) == 1 and rows[0]["is_event"] is False
assert "bands_series" not in rows[0] and rows[0]["bands_at_max_dba"] is not None and rows[0]["bands_at_max_dbc"] is not None
rows = run(bandy, cls=None, all_passes=True)
assert rows[0]["is_event"] is False and len(rows[0]["bands_series"]) == 8
rows = run(bandy, cls="A")
assert rows[0]["is_event"] is True and len(rows[0]["bands_series"]) == 8
main.OCT_SERIES_ALL = False
# 3. a pass with no band readings at all has no bands_series key
assert "bands_series" not in run([(loud, None), (loud, [None] * 4)])[0]
# 4. off (the default): the row is as before: peak bands only, no series
r = run([(loud, [band(1), band(2), band(3), band(4)])], on=False)[0]
assert "bands_series" not in r and r["bands_at_max_dba"] == band(2)
# 5. a long pass stops at its cap (max_seconds x 4 + 8) and the row still closes
main.OCT_SERIES = True
pt = main.PassTracker(max_seconds=10.0)
assert pt.series_max == 48
out = []
for k in range(12): out += pt.update(T + k, [(55.0, 65.0)] * 4, None, (55.0, 65.0))
for k in range(9): out += pt.update(T + 12 + k, loud, "A", loud[0], None, [band(k)] * 4)
out += [x for x in [pt.flush()] if x]
assert out and all(len(x["bands_series"]) <= 48 for x in out), [len(x.get("bands_series", [])) for x in out]
# 6. a second vehicle splits the pass: the new pass's series starts again at 0 with its own readings only
a, b, c = [(90.0, 100.0)] * 4, [(78.0, 85.0)] * 4, [(92.0, 102.0)] * 4
rows = run([(a, [band(1)] * 4), (b, [band(2)] * 4), (c, [band(3)] * 4)])
assert len(rows) == 2, rows
first, second = rows[0]["bands_series"], rows[1]["bands_series"]
assert [x[1] for x in first] == [1.0] * 4 + [2.0] * 4 and [x[0] for x in first] == list(range(8)), first
assert [x[1] for x in second][0] == 3.0 and second[0][0] == 0, second
# 7. the tracker forgets an open pass's series on reset()
main.OCT_SERIES = True
pt = main.PassTracker()
for k in range(12): pt.update(T + k, [(55.0, 65.0)] * 4, None, (55.0, 65.0))
pt.update(T + 12, loud, "A", loud[0], None, [band(1)] * 4)
assert pt.series
pt.reset()
assert pt.series == []
main.OCT_SERIES = False
main.OCT_SERIES_ALL = False
print("OCT_SERIES: events only unless =all; every reading kept in order with its quarter-second offset, None readings skipped, capped, split restarts at 0, off by default")
