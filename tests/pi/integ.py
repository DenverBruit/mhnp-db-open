import os, sys, tempfile, pathlib, types, re
os.environ.update(DENVER_311_URL="file:///MHNP/tests/m311/form.html?behave=ok", REPORT_DIR=tempfile.mkdtemp(), STATION_ID="meter-01")
src = open("smoke2.py").read().split("# --- classification")[0]      # reuse the stubs + module import from the main.py test
exec(src)
sys.path.insert(0, "/MHNP/src")
import denver_311; denver_311.STEP_TIMEOUT_MS = 3000
main.submit_daily_summary_report = denver_311.submit_daily_summary_report
from datetime import timedelta
start, end = main.local_day_bounds_utc()
main.log_exceedance(main.iso_utc(start + timedelta(hours=20)), 91.0, 96.0, False, "A")
main.log_exceedance(main.iso_utc(start + timedelta(hours=21)), 78.0, 94.0, False, "LF")
status = []
db = FakeDB()          # the shared fake database; the station's address is the placeholder one, and the public pin is the report location
db.stations["meter-01"] = {"id": "meter-01", "name": "Federal Blvd Monitor", "address": "1234 Federal Blvd, Denver, CO 80211",
                           "report_location": "1234 Federal Blvd, Denver, CO 80211"}
db.add_report(1)
main.sb = db; main.CLOUD_ENABLED = True; main.state.station_id = "meter-01"
main._process_report({"id": 1}, "meter-01")
status = db.report(1)
print(status)
assert status["status"] == "completed" and "25-00012345" in status["message"], status
print("main -> real denver_311 -> mock form OK")
