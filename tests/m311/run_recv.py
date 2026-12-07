import os, sys, json, threading, tempfile, logging
from http.server import BaseHTTPRequestHandler, HTTPServer
got = []
class H(BaseHTTPRequestHandler):
    def do_POST(self):
        got.append(json.loads(self.rfile.read(int(self.headers['Content-Length'])))); self.send_response(200); self.end_headers()
    def log_message(self, *a): pass
srv = HTTPServer(("127.0.0.1", 8765), H); threading.Thread(target=srv.serve_forever, daemon=True).start()
base = "file:///MHNP/tests/m311/form.html"
os.environ.update(REPORT_DIR=tempfile.mkdtemp(), REPORTER_FIRST_NAME="Mile High", REPORTER_LAST_NAME="Noise Project", REPORTER_EMAIL="team@example.org", REPORTER_PHONE="303-555-0142")
sys.path.insert(0, "/MHNP/src"); import denver_311 as d
d.STEP_TIMEOUT_MS = 3000
desc = d.build_summary_description(summary_date="2026-09-29", address="1234 Federal Blvd, Denver, CO 80211", total_count=3, lf_count=2, peak_db=91.4)
for behave in ("ok", "stuck"):
    got.clear(); d.DENVER_311_URL = f"{base}?behave={behave}"
    ok, msg, *_ = d._file_report(desc, "1234 Federal Blvd, Denver, CO 80211", f"r_{behave}", mode="submit")
    import time; time.sleep(0.3)
    print(behave, "-> ok:", ok, "| submissions received by the form:", len(got))
    assert len(got) == 1 and got[0]["n"] == 1, got           # Submit Case is clicked exactly once, even when nothing confirms it
    assert got[0]["desc"] == desc                             # the full text reaches the Description box unchanged
    assert got[0]["contact"] == ["Mile High", "Noise Project", "team@example.org", "303-555-0142"], got[0]["contact"]
got.clear(); d.DENVER_311_URL = f"{base}?behave=ok"
d._file_report(desc, "1234 Federal Blvd, Denver, CO 80211", "r_review", mode="review"); time.sleep(0.3)
assert got == [], "review mode must not submit"
print("received text/contact OK, exactly one click, review mode never submits")
