"""A meter with FILE_311=0 (every new meter, and every Pi Zero 2): it never loads the browser library, its report thread stops at
once without asking the database for reports, and the watchdog doesn't miss it."""
import os, sys, types
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("import main, siren_detector as sdm")[0])
os.environ["FILE_311"] = "0"
os.environ.pop("ROLE", None)
import main
sys.path.insert(0, "/MHNP/tests")
from fakedb import FakeDB

assert not main.IS_FILER and not main.FILE_311
assert main.submit_daily_summary_report is None and "denver_311" not in sys.modules and "playwright" not in sys.modules
assert main.case_number_in("Case 25-0012345") is None
print("FILE_311=0: denver_311 / Playwright never imported")

db = FakeDB(); main.sb = db; main.CLOUD_ENABLED = True
main.report_listener()                                   # returns at once
assert db.calls == [], db.calls
print("FILE_311=0: the report thread exits without asking for reports")

main.state.threads_started = True
import time as _t
main.state.sensor_beat = _t.monotonic()
names = [n for n in main.WORKER_THREADS if n != "reports"]
real_enum = main.threading.enumerate
main.threading.enumerate = lambda: [types.SimpleNamespace(name=n, is_alive=lambda: True) for n in names]
assert main.monitor_problem() is None, main.monitor_problem()
main.threading.enumerate = real_enum
print("FILE_311=0: the watchdog doesn't expect the report thread")
print("FILE_311 OFF OK")
os._exit(0)
