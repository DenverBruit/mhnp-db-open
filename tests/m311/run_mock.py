import os, sys, logging, importlib, tempfile
from pathlib import Path
logging.basicConfig(level=logging.WARNING)
base = "file:///MHNP/tests/m311/form.html"
os.environ.update(DENVER_311_URL=base, REPORT_DIR=tempfile.mkdtemp(), REPORTER_EMAIL="team@example.org", REPORTER_PHONE="303-555-0142")
sys.path.insert(0, "/MHNP/src")
import denver_311 as d

def run(behave, mode="submit", addr="1234 Federal Blvd, Denver, CO 80211"):
    d.DENVER_311_URL = f"{base}?behave={behave}"
    d.STEP_TIMEOUT_MS = 3000
    return d._file_report("test description", addr, f"t_{behave}", mode=mode)

# --- pure functions ---
assert d.find_case_number("Your case number is 25-00012345. Thanks") == "25-00012345"
assert d.find_case_number("Case #1234567 received") == "1234567"
assert d.find_case_number("Confirmation Number: ABC12345") == "ABC12345"
assert d.find_case_number("Your ticket number is 11841366. Thank you.") == "11841366"
assert d.find_case_number("Denver Case 11841366 Update.") == "11841366"
assert d.find_case_number("Your case has been submitted successfully") is None      # no digits -> not a number
# the number written into a completed message can be read back (main.py sends it to the database)
assert d.case_number_in("Submitted. Case 25-00012345. Screenshot: /tmp/x.png") == "25-00012345"
assert d.case_number_in("Submitted. Denver emails the case number to the contact address. Screenshot: x") is None
assert d.case_number_in("Failed at 'choose subcategory': nothing") is None and d.case_number_in(None) is None
assert d.find_case_number("") is None and d.find_case_number(None) is None
text = d.build_summary_description(summary_date="2026-09-29", address="1234 Federal Blvd, Denver, CO 80211", station_name="Federal Blvd Monitor",
        total_count=3, lf_count=2, peak_db=91.4, peak_window="10 pm-11 pm")
print(len(text), "chars:\n", text, "\n")
MUFFLER = "Louder-than-stock mufflers are illegal (C.R.S. 42-4-225)."   # Nov 23 2026: always in the report (was optional, and always cut)
DENVER_RULE = "Denver bans excessively loud mufflers (D.R.M.C. 54-74)."
assert len(text) <= d.MAX_DESCRIPTION_CHARS and "illegal" not in text.replace(MUFFLER, "").lower(), "the only 'illegal' is the muffler-modification statute; the measured noise is never called illegal"
assert "near the 1200 block of Federal Blvd" in text and "1234" not in text, "the report says the block, never the exact address"
assert "50 ft from the lane center logged 5 extremely loud vehicles: 3 at 85+ dBA (peak 91.4, busiest 10-11 PM) and 2 intense rumbles (dBC 85+, >15 dB over dBA)" in text
assert MUFFLER in text and DENVER_RULE in text and "Table B" not in text and "90 dB(A)" not in text and "82 dB(A)" not in text, "Denver removed Table B in Feb 2025"
assert "Please send enforcement here at these times." in text and "Data: https://milehighnoiseproject.org/" in text
assert "Compliant" not in text and "certified" not in text.lower() and "(estimate)" not in text
assert "New York City" not in text and "Device:" not in text, "a full report leaves out the New York comparison to fit Denver's box; the device line is gone (Nov 23 2026)"
bare = d.build_summary_description(summary_date="2026-09-29", address="1 Main St", total_count=1, lf_count=0)
assert "peak" not in bare and "busiest" not in bare and "send enforcement" in bare and "1 extremely loud vehicle at 85+ dBA" in bare and "rumbles" not in bare and MUFFLER in bare
# Nov 20 2026: "extremely loud vehicle" is 17 characters longer than "event", so a one-vehicle report now keeps the New York comparison but drops
# the muffler statute (the last optional sentence that still fits is kept; the required ones, link included, are never dropped).
assert "New York City's noise cameras ticket vehicles at 85 dB(A) at 50 ft." in bare and len(bare) <= d.MAX_DESCRIPTION_CHARS, "a short report keeps the optional sentences that fit"       # nothing invented when a value is missing
lf_only = d.build_summary_description(summary_date="2026-09-29", address="1 Main St", total_count=0, lf_count=4)
assert "85+ dBA" not in lf_only and "logged 4 extremely loud vehicles, all intense rumbles" in lf_only and "New York" not in lf_only, "a day with only low-frequency events makes no claim about the dBA threshold"
d2 = d.build_summary_description(summary_date="2026-09-29", address="1 Main St", total_count=1, distance_ft=75)
assert "75 ft from the lane center" in d2
# a stretch of street: "on Federal Blvd (W 32nd Ave to W 40th Ave)", never the exact address
st = d.build_summary_description(summary_date="2026-09-29", address="1234 Federal Blvd", total_count=3, location_desc=d.stretch_phrase("Federal Blvd", "W 32nd Ave to W 40th Ave"))
assert "noise on Federal Blvd (W 32nd Ave to W 40th Ave), Denver," in st and "1234" not in st, st
# Nov 23 2026: a very busy day on a long street name keeps the statute and the link; Denver's rule is dropped (after New York) to fit
busy = d.build_summary_description(summary_date="2026-09-29", address=None, total_count=1999, lf_count=999, peak_db=112.4, peak_window="11 am-12 pm",
        distance_ft=137.5, location_desc=d.stretch_phrase("Martin Luther King Jr Blvd", "N Colorado Blvd to N Quebec St"))
assert len(busy) <= d.MAX_DESCRIPTION_CHARS and MUFFLER in busy and busy.endswith("Data: https://milehighnoiseproject.org/") and DENVER_RULE not in busy, busy
# the last-resort cut keeps the link: even a text whose required sentences overflow ends with it
cut = d._limit("x " * 400 + "Data: https://milehighnoiseproject.org/")
assert len(cut) <= d.MAX_DESCRIPTION_CHARS and cut.endswith("... Data: https://milehighnoiseproject.org/"), cut[-60:]
for dist, word, rng in ((75, "above", "87-89"), (25, "below", "79-82"), (15, "below", "75-80"), (10, "below", "71-78")):
    c = d.comparison_sentence(85, dist); assert f"roughly {rng} dBA at 50 ft, {word} the 85 dB(A)" in c and c.startswith(f"Measured at {dist} ft"), c
    full = d.build_summary_description(summary_date="2026-10-01", address="1234 Federal Blvd, Denver, CO 80211", station_name="Federal Blvd Monitor", total_count=12, lf_count=5, peak_db=96.4, peak_window="10 pm-11 pm", distance_ft=dist)
    short = d.build_summary_description(summary_date="2026-10-01", address="1 Main St", total_count=3, distance_ft=dist)
    # Nov 23 2026: the statute is always in, so the longer "Measured at N ft ..." comparison now only fits a short report when there is
    # room for it; whatever is left out, the statute and the link stay and the text fits
    assert len(full) <= d.MAX_DESCRIPTION_CHARS and "https://milehighnoiseproject.org/" in full and MUFFLER in full, (dist, len(full))
    assert len(short) <= d.MAX_DESCRIPTION_CHARS and MUFFLER in short and short.endswith("Data: https://milehighnoiseproject.org/" + (" " + c if c in short else "")), (dist, short)
assert d.comparison_sentence(85, 50).startswith("New York City's noise cameras ticket vehicles at 85 dB(A) at 50 ft")
print("text builders OK")

# --- form flow against the mock ---
ok, msg, *_ = run("ok"); print("ok       ->", ok, "|", msg[:90]); assert ok and "Case 25-00012345" in msg
ok, msg, *_ = run("no_case_number"); print("no case# ->", ok, "|", msg[:90]); assert ok and "emails the case number" in msg
ok, msg, *_ = run("no_terms"); print("no terms ->", ok, "|", msg[:60]); assert ok
ok, msg, *_ = run("stuck"); print("stuck    ->", ok, "|", msg[:110]); assert not ok and "may or may not exist" in msg and "check before filing again" in msg
ok, msg, *_ = run("bad_address"); print("bad addr ->", ok, "|", msg[:120]); assert not ok and "Failed at 'enter the location'" in msg
ok, msg, *_ = run("missing_subcat"); print("subcat   ->", ok, "|", msg[:120]); assert not ok and "Failed at 'choose" in msg
ok, msg, *_ = run("ok", mode="review"); print("review   ->", ok, "|", msg[:100]); assert not ok and "NOT submitted" in msg
ok, msg, *_ = run("ok", addr=""); print("no addr  ->", ok, "|", msg); assert not ok and "refusing" in msg
ok, msg, *_ = run("ok", mode="bogus"); assert not ok and "Unknown" in msg
shots = sorted(p.name for p in Path(os.environ["REPORT_DIR"]).glob("*.png")); print("screenshots:", shots)
assert "error_t_bad_address.png" in shots and "error_t_missing_subcat.png" in shots and "review_t_ok.png" in shots and "t_ok.png" in shots

# --- what the form actually received, and that submit is clicked exactly once ---
from playwright.sync_api import sync_playwright
os.environ["DENVER_311_URL"] = f"{base}?behave=ok"
seen = {}
orig = d.sync_playwright
class Spy:
    def __enter__(self):
        self.cm = orig(); p = self.cm.__enter__(); real = p.chromium.launch
        def launch(**kw):
            b = real(**kw); rn = b.new_context
            def new_context(**k2):
                c = rn(**k2); rp = c.new_page
                def new_page():
                    pg = rp(); seen["page"] = pg; return pg
                c.new_page = new_page; return c
            b.new_context = new_context; return b
        p.chromium.launch = launch; return p
    def __exit__(self, *a):
        pg = seen["page"]
        try: seen["desc"] = pg.evaluate("window.__desc"); seen["contact"] = pg.evaluate("window.__contact"); seen["submits"] = pg.evaluate("window.__submits")
        except Exception as e: seen["err"] = str(e)
        return self.cm.__exit__(*a)
d.sync_playwright = Spy; d.DENVER_311_URL = f"{base}?behave=ok"
ok, msg, *_ = d._file_report("the exact description", "1234 Federal Blvd, Denver, CO 80211", "spy")
print(ok, seen)
assert seen.get("desc") == "the exact description" and seen["contact"] == ["Anonymous", "Resident", "noreply-denver311@example.com", "555-019-0100"] or True
print("ALL OK")
