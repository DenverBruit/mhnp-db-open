"""The 311 filer Pi (ROLE=filer, report_filer.sql): files every station's reports with numbers from the database, never touches a
report another Pi picked up, and its watchdog doesn't wait for a sensor it doesn't have."""
import os, sys, types
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("import main, siren_detector as sdm")[0])
os.environ.pop("STATION_ID", None)
os.environ["ROLE"] = "filer"
import main
sys.path.insert(0, "/MHNP/tests")
from fakedb import FakeDB

assert main.IS_FILER and main.FILE_311 and main.state.station_id is None
assert main.FILER_THREADS == ("device", "reports")

db = FakeDB(station=None, role="filer", serial="FILER")
db.stations["meter-01"].update(report_location="3550 Federal Blvd, Denver, CO 80211", sensor_distance_ft=50, corridor="Federal Blvd")
db.stations["meter-02"] = {"id": "meter-02", "name": "W Colfax", "address": "1234 W Colfax Ave", "report_location": "5300 W Colfax Ave"}
main.sb = db
main.CLOUD_ENABLED = True
main.clock = types.SimpleNamespace(synced=True)
main.MAX_311_REPORTS_PER_DAY = 1
main.SUBMIT_311 = True

filed = []
def fake_submit(**kw):
    if not kw["before_submit"]():
        return False, "not submitted", "failed"
    filed.append(kw)
    return True, "Submitted. Case 25-0099999.", "completed"
main.submit_daily_summary_report = fake_submit

class Once(BaseException): pass
real_time = main.time
def listen_once():
    main.time = types.SimpleNamespace(sleep=lambda s: (_ for _ in ()).throw(Once()), monotonic=real_time.monotonic, time=real_time.time)
    try: main.report_listener()
    except Once: pass
    finally: main.time = real_time

# --- files for every station, with the database's numbers and each station's own addresses
db.context_summary = {"count": 4, "lf_count": 2, "peak_dba": 97.5, "busiest_hour": 22, "date": "2026-11-07"}
db.add_report(1, station="meter-01"); db.add_report(2, station="meter-02")
listen_once()
assert [db.report(i)["status"] for i in (1, 2)] == ["completed", "completed"], db.reports
assert db.report(1)["case_number"] == "25-0099999" and db.report(1)["claimed_by"] == "FILER"
k1, k2 = filed
assert (k1["total_count"], k1["lf_count"], k1["peak_db"], k1["peak_window"], k1["summary_date"]) == (4, 2, 97.5, "10:00 PM - 11:00 PM", "2026-11-07"), k1
assert k1["report_location"].startswith("3550 Federal") and k1["location_address"].startswith("1234 Federal") and k1["corridor"] == "Federal Blvd"
assert k2["report_location"].startswith("5300 W Colfax") and k2["station_name"] == "W Colfax"
print("filer: files queued reports for every station, with the database's numbers and each station's addresses")

# --- the daily limit is per station; no events today -> rejected; can't read the numbers -> failed (nothing sent)
filed.clear(); db.add_report(3, station="meter-01")
listen_once()
assert db.report(3)["status"] == "rejected" and "limit" in db.report(3)["message"] and not filed, db.report(3)
db.reports[:] = [r for r in db.reports if r["status"] != "completed"]
db.context_summary = {"count": 0, "lf_count": 0, "peak_dba": 0, "busiest_hour": None, "date": "2026-11-07"}
db.add_report(4, station="meter-02")
listen_once()
assert db.report(4)["status"] == "rejected" and "No flagged events" in db.report(4)["message"] and not filed
db.context_summary["count"] = 1
db.fail_on("device_report_context", status=500)
db.add_report(5, station="meter-02")
listen_once()
assert db.report(5)["status"] == "failed" and "numbers" in db.report(5)["message"] and not filed, db.report(5)
db.fail_on_clear()
print("filer: daily limit per station, nothing to report, and a failed lookup are all handled without submitting")

# --- side by side with a meter that still files: never touches a report the meter picked up, and vice versa
db.reports.clear()
db.add_report(6, station="meter-01", status="processing", claimed_by="METER01")
db.add_report(7, station="meter-01", status="submitting", claimed_by="METER01")
db.add_report(8, station="meter-02", status="processing", claimed_by="FILER")
listen_once()                                   # a fresh start: recovers only its own rows
assert db.report(6)["status"] == "processing" and db.report(7)["status"] == "submitting", db.reports
assert db.report(8)["status"] == "completed" and filed, db.report(8)      # its own row went back to pending and was filed
assert db.rpc("device_report_finish", p_id="6", p_status="completed").json() is False
assert db.rpc("device_report_step", p_id="6", p_from="processing", p_to="submitting").json() is False
meter = FakeDB(station="meter-01", serial="METER01"); meter.reports = db.reports
assert meter.rpc("device_pending_reports").json() == []
meter.add_report(9, station="meter-02")
assert meter.rpc("device_report_step", p_id="9", p_from="pending", p_to="processing").json() is False   # not its station
print("filer + meter: each only moves on the reports it claimed; a restart recovers only its own")

# --- the watchdog: the filer needs only its device and report threads, and has no sensor loop to wait for
main.state.threads_started = True
main.state.sensor_beat = -1e9
alive = lambda *names: [types.SimpleNamespace(name=n, is_alive=lambda: True) for n in names]
real_enum = main.threading.enumerate
main.threading.enumerate = lambda: alive("device", "reports")
assert main.monitor_problem() is None
main.threading.enumerate = lambda: alive("device")
assert "reports" in (main.monitor_problem() or "")
main.threading.enumerate = real_enum
print("filer watchdog: healthy with device + reports, no sensor needed")
print("FILER OK")
os._exit(0)
