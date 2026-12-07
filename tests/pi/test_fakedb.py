"""The shared fake database follows the rules of sql/device_auth.sql (so the Pi tests that rely on it mean something)."""
import re, sys
sys.path.insert(0, "/MHNP/tests")
from fakedb import FakeDB

db = FakeDB()
def call(fn, **a): return db.rpc(fn, **a)

# every function the fake answers exists in the SQL with the same argument names (so a renamed argument breaks here, not on a meter)
sql = open("/MHNP/src/device_auth.sql").read() + open("/MHNP/src/research_data.sql").read() + open("/MHNP/src/passes.sql").read() + open("/MHNP/src/calibration.sql").read() + open("/MHNP/src/report_filer.sql").read()
defs = {m.group(1): [a.split()[0] for a in m.group(2).split(",")] for m in re.finditer(r"create or replace function public\.(device_\w+)\(([^)]*)\)", sql)}
mine = {n[1:] for n in dir(db) if n.startswith("_device_")}
assert mine == set(defs), (mine ^ set(defs))
import inspect
for fn, args in defs.items():
    fake_args = ["p_token"] + list(inspect.signature(getattr(db, "_" + fn)).parameters)
    assert fake_args == args, (fn, fake_args, args)
print("fake matches the %d device_* functions in the SQL files" % len(defs))

# the token
db.token_ok = False; assert call("device_station").status_code == 403; db.token_ok = True
assert db.request("POST", "rpc/device_station", json={"p_token": "short"}).status_code == 403
assert call("no_such_function").status_code == 404
# the 311 queue: claim once, only the allowed steps, only this station, outcome only from processing/submitting
r = db.add_report(1); db.add_report(2, station="meter-02")
assert [x["id"] for x in call("device_pending_reports").json()] == [1]
assert call("device_report_step", p_id="1", p_from="pending", p_to="processing").json() is True
assert call("device_report_step", p_id="1", p_from="pending", p_to="processing").json() is False      # a second claim loses
assert call("device_report_step", p_id="2", p_from="pending", p_to="processing").json() is False      # another station's report
assert call("device_report_step", p_id="1", p_from="pending", p_to="completed").status_code == 400
assert call("device_report_finish", p_id="1", p_status="pending").status_code == 400
assert call("device_report_step", p_id="1", p_from="processing", p_to="submitting").json() is True
assert call("device_reports_recover").status_code == 204 and r["status"] == "unconfirmed" and "restarted while submitting" in r["message"]
assert call("device_report_finish", p_id="1", p_status="completed").json() is False                    # already unconfirmed: cannot be overwritten
assert call("device_completed_count").json() == 0
r2 = db.add_report(3); call("device_report_step", p_id="3", p_from="pending", p_to="processing"); call("device_reports_recover")
assert r2["status"] == "pending"
call("device_report_step", p_id="3", p_from="pending", p_to="processing"); assert call("device_report_finish", p_id="3", p_status="completed", p_message="x" * 400, p_case_number=" 25-0012345 ").json() is True
assert db.report(3)["case_number"] == "25-0012345"                                              # kept, trimmed, only for a completed report
assert len(r2["message"]) == 300 and call("device_completed_count").json() == 1
# readings: stored once, a copy answers false, an unassigned device is refused
row = {"timestamp": "2026-10-01T00:00:00+00:00", "dba": 80, "dbc": 90, "event_class": "A"}
assert call("device_push_reading", p_row=row).json() is True and call("device_push_reading", p_row=row).json() is False
assert call("device_push_reading", p_row=dict(row, dba=500)).status_code == 400
db.device["station_id"] = None
assert call("device_push_reading", p_row=row).status_code == 400 and call("device_pending_reports").json() == []
assert call("device_station").json()["station"] is None
print("fake database rules OK")
