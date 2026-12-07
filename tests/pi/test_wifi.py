"""Wi-Fi signal: read from /proc/net/wireless, weakest value kept between reports, one warning when weak, sent to the database
with the health message, and wifi_signal.sql adds the columns and the two device_seen lines."""
import os, re, sys
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("import main, siren_detector as sdm")[0])
import main
sys.path.insert(0, "/MHNP/tests")
from fakedb import FakeDB

HEAD = ("Inter-| sta-|   Quality        |   Discarded packets               | Missed | WE\n"
        " face | tus | link level noise |  nwid  crypt   frag  retry   misc | beacon | 22\n")
def proc(level, iface="wlan0"):
    p = "/MHNP/tmp/wireless.txt"; os.makedirs(os.path.dirname(p), exist_ok=True)
    open(p, "w").write(HEAD + (f" {iface}: 0000   60.  {level}.  -256        0      0      0      0      0        0\n" if level is not None else ""))
    return p

assert main._wifi_signal_dbm(proc(-52)) == -52
assert main._wifi_signal_dbm(proc(None)) is None              # no Wi-Fi interface (Ethernet) or not connected
assert main._wifi_signal_dbm(proc(70)) is None                # a driver that reports 0-100 can't be read as dBm
assert main._wifi_signal_dbm("/MHNP/tmp/does-not-exist") is None
print("signal read from /proc/net/wireless")

# HealthWatch: keeps the weakest reading, warns once when weak, warns again only after it recovered
levels = iter([-60, -80, -82, -70, -62, -78])
main._wifi_signal_dbm = lambda *a: next(levels)
main._cpu_temp_c = lambda: 40.0; main._throttled = lambda: 0; main._fan_on = lambda: None
warnings = []
main.log.warning = lambda msg, *a, **k: warnings.append(msg % a if a else msg)
hw = main.HealthWatch()
for _ in range(3): hw.sample()
assert sum("Wi-Fi signal is weak" in w for w in warnings) == 1, warnings   # -80 then -82: one warning, not two
r = hw.report()
assert r["wifi_signal_dbm"] == -82 and r["wifi_signal_min_dbm"] == -82, r
hw.sample(); hw.sample()                                      # -70, -62: recovered
r = hw.report()
assert r["wifi_signal_dbm"] == -62 and r["wifi_signal_min_dbm"] == -70, r   # weakest since the last report only
hw.sample()                                                   # -78: weak again after recovering
assert sum("Wi-Fi signal is weak" in w for w in warnings) == 2, warnings
print("weakest kept between reports; warns once per dip")

# no Wi-Fi at all: nothing weak is claimed and the fields are null
main._wifi_signal_dbm = lambda *a: None
hw = main.HealthWatch(); hw.sample(); r = hw.report()
assert r["wifi_signal_dbm"] is None and r["wifi_signal_min_dbm"] is None
print("no Wi-Fi: fields empty")

# reaches the database with the alive message
db = FakeDB(); main.sb = db
main._wifi_signal_dbm = lambda *a: -66
hw = main.HealthWatch(); hw.sample()
assert db.rpc("device_seen", p_health=hw.report()).ok
assert db.device["health"]["wifi_signal_dbm"] == -66
print("sent with device_seen")

# the SQL file: columns, the two device_seen lines, same grants, and whats_installed knows it
sql = open("/MHNP/src/wifi_signal.sql").read()
for col in ("wifi_signal_dbm", "wifi_signal_min_dbm"):
    assert f"add column if not exists {col} integer" in sql
    assert re.search(rf"{col}\s*=\s*case when p_health \? '{col}' then \(p_health->>'{col}'\)::integer else {col} end", sql), col
assert "grant execute on function public.device_seen(text, jsonb) to anon, authenticated, service_role" in sql
assert "revoke all on function public.device_seen(text, jsonb) from public" in sql
# nothing the earlier version stored is dropped
cal = open("/MHNP/src/calibration.sql").read()
cols = lambda s: set(re.findall(r"^\s+(\w+)\s+= ", s[s.index("create or replace function public.device_seen"):], re.M))
assert cols(cal) <= cols(sql), cols(cal) - cols(sql)
assert "wifi_signal.sql" in open("/MHNP/src/whats_installed.sql").read()
print("wifi_signal.sql keeps every device_seen field and adds the two new ones")
