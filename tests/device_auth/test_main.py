import os, sys, json, time, subprocess, pathlib, tempfile
S = os.environ["S"]
sys.path.insert(0, S + "/stubs"); sys.path.insert(0, "/MHNP/src")
os.environ.update(SUPABASE_URL="http://localhost:3999/..", SUPABASE_KEY="sb_publishable_test",
                  DEVICE_TOKEN=open(S + "/tok1").read().strip(), SUBMIT_311="0")
import requests
import main
# the stand-in has no /rest/v1 prefix: point the client at PostgREST's root
class Shim(main.Supabase):
    def request(self, method, table, **kw):
        kw.setdefault("timeout", 8); prefer = kw.pop("prefer", None); headers = dict(kw.pop("headers", None) or {})
        if prefer: headers["Prefer"] = prefer
        return requests.request(method, f"http://localhost:3999/{table}", headers=headers, **kw)
main.sb = Shim("x", "k", main.DEVICE_TOKEN)
psql = lambda q: subprocess.run(["psql","-h","/MHNP/tmp","-p","54329","-U","postgres","-d","t","-tA","-c",q],capture_output=True,text=True).stdout.strip()
ok = lambda c, m: print(("PASS " if c else "FAIL ") + m) or (c or sys.exit(1))

ok(main.CLOUD_ENABLED, "cloud on with url + key + token")
main.clock._synced = True
main.DB_PATH = pathlib.Path(tempfile.mkdtemp()) / "d.db"; main.init_db()

# station lookup like device_loop does
res = main.sb.rpc("device_station"); info = res.json()
ok(info["station_id"] == "meter-01" and info["station"]["address"], "device_station gives station + address")
main.state.station_id = "meter-01"
meta = main.get_station_metadata("meter-01", force=True)
ok(meta.get("address") == "1234 Federal Blvd", "get_station_metadata via token")

# event: store, then the same event again (retry) must not double
ts = "2026-10-09T05:00:00.500+00:00"
before = int(psql("select count(*) from noise_logs"))
ok(main.push_reading(92.3, 108.0, ts, is_siren=False, event_class="A_LF", audio_group="vehicle_light", audio_labels='{"car":0.8}'), "push event")
ok(main.push_reading(92.3, 108.0, ts, is_siren=False, event_class="A_LF"), "push same event again -> accepted as copy")
ok(int(psql("select count(*) from noise_logs")) == before + 1, "only one row stored")
ok(main.push_reading(64.0, 71.0, ts, is_siren=False, event_class=None), "heartbeat at same instant still stored")

# offline-buffer path: row in SQLite gets marked synced
main.log_exceedance if hasattr(main, "log_exceedance") else None
# report flow (SUBMIT_311=0 -> dry run rejection after claim)
psql("insert into pending_reports (station_id, status, processed_at) values ('meter-01', 'completed', now())")  # one filed today
main.MAX_311_REPORTS_PER_DAY = 1
psql("insert into pending_reports (station_id) values ('meter-01')")
rid = psql("select max(id) from pending_reports")
main.sb.rpc("device_reports_recover").raise_for_status()
reps = main.sb.rpc("device_pending_reports", p_limit=5).json()
ok(any(str(r["id"]) == rid for r in reps), "pending report visible to its Pi")
main.today_summary = lambda: {"count": 3, "lf_count": 1, "date": "2026-10-09", "peak_dba": 92.3, "peak_window": "7-8 PM"}
main._process_report(next(r for r in reps if str(r["id"]) == rid), "meter-01")
ok(psql(f"select status||'|'||message from pending_reports where id={rid}") == "rejected|Daily report limit reached for this station", "daily limit counted through token")
psql("insert into pending_reports (station_id) values ('meter-01')"); rid2 = psql("select max(id) from pending_reports")
main.MAX_311_REPORTS_PER_DAY = 0
main._process_report({"id": int(rid2)}, "meter-01")
ok(psql(f"select status||'|'||message from pending_reports where id={rid2}") == "rejected|Dry run (SUBMIT_311=0)", "claim + finish ran through token")
ok(main._completed_count("meter-01") == 1, "completed count (other stations not counted)")
main.refresh_total_submitted("meter-01"); ok(main.state.total_submitted == 1, "refresh_total_submitted")
ok(main._claim_report(rid) is False, "cannot re-claim a finished report")

# alive + health
psql("update devices set last_seen = null where hardware_serial='SER1'")
r = main.sb.rpc("device_seen", p_health=main.HealthWatch().report()); ok(r.ok, "device_seen with health")
ok(psql("select last_seen is not null from devices where hardware_serial='SER1'") == "t", "last_seen set")

# revoke -> 403, event stays local
psql("select public.revoke_device_token('SER1')")
ok(main.push_reading(95.0, 99.0, "2026-10-09T05:05:00+00:00", is_siren=False, event_class="A") is False, "revoked token: upload refused")
ok(main.sb.rpc("device_station").status_code == 403, "revoked token: 403")
print("ALL PASS")
