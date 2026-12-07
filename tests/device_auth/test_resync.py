import os, sys, pathlib, tempfile, threading, time, sqlite3, subprocess
S=os.environ["S"]; sys.path[:0]=[S+"/stubs","/MHNP/src"]
os.environ.update(SUPABASE_URL="x", SUPABASE_KEY="sb_publishable_test", DEVICE_TOKEN=open(S+"/tok1").read().strip(), RESYNC_MIN_AGE_SECONDS="0")
import requests, main
class Shim(main.Supabase):
    def request(self, method, table, **kw):
        kw.pop("prefer",None); kw.pop("headers",None); return requests.request(method, f"http://localhost:3999/{table}", **kw)
main.sb = Shim("x","k",main.DEVICE_TOKEN); main.clock._synced=True; main.state.station_id="meter-01"
main.DB_PATH = pathlib.Path(tempfile.mkdtemp())/"d.db"; main.init_db()
# 3 events recorded while offline; then the network "comes back" and one of them had in fact already reached Supabase
for i,(a,c) in enumerate([(90,100),(95,99),(86,104)]):
    main.log_exceedance(f"2026-10-08T20:0{i}:00.000+00:00", a, c, False, "A")
main.push_reading(95, 99, "2026-10-08T20:01:00.000+00:00", is_siren=False, event_class="A")   # reached the DB, Pi never heard back
main.RESYNC_MIN_AGE_SECONDS = 0
threading.Thread(target=main.resync_offline_records, daemon=True).start(); time.sleep(4)
left = sqlite3.connect(main.DB_PATH).execute("select count(*) from exceedances where synced=0").fetchone()[0]
n = subprocess.run(["psql","-h","/MHNP/tmp","-p","54329","-U","postgres","-d","t","-tA","-c","select count(*) from noise_logs where \"timestamp\" between '2026-10-08 20:00:00+00' and '2026-10-08 20:03:00+00'"],capture_output=True,text=True).stdout.strip()
print("unsynced left on Pi:", left, "| rows in DB:", n)
assert left == 0 and n == "3"; print("PASS resync with a duplicate in flight")
