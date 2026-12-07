"""filer_alerts.sql: structure checks (no database needed).

The 10-minute job's wrapper, check_alerts_and_ping, is redefined by several alert files and the last one run wins. These checks
make sure filer_alerts.sql's copy keeps every hook the newest earlier copy (data_alerts.sql) has, adds the filer check with its
own error guard, and that whats_installed knows the file. The behaviour itself (silent while being set up, offline, no repeat,
daily reminder, back, revoked, muted) was checked against the real database in a rolled-back transaction:
tests/sql/filer_alerts_live_check.sql (paste it into the Supabase SQL editor; it always ends in an error that rolls it back).
"""
import re

filer = open("/MHNP/src/filer_alerts.sql").read()
data = open("/MHNP/src/data_alerts.sql").read()
installed = open("/MHNP/src/whats_installed.sql").read()


def wrapper(sql):
    m = re.search(r"create or replace function public\.check_alerts_and_ping\(\).*?\$fn\$(.*?)\$fn\$", sql, re.S)
    assert m, "no check_alerts_and_ping in file"
    return m.group(1)


def hooks(body):
    return set(re.findall(r"to_regprocedure\('public\.(\w+)\(boolean\)'\)", body)) | set(re.findall(r"perform \* from public\.(\w+)\(\)", body))


old, new = wrapper(data), wrapper(filer)
missing = hooks(old) - hooks(new)
assert not missing, f"filer_alerts.sql's wrapper drops: {missing}"
assert "check_filer_alerts" in hooks(new), "wrapper does not run check_filer_alerts"
assert re.search(r"begin\s+perform public\.check_filer_alerts\(\);\s+exception when others", new), "filer check has no error guard"
assert "heartbeat_url" in new and "net.http_get" in new, "heartbeat ping lost"

body = re.search(r"function public\.check_filer_alerts.*?\$fn\$(.*?)\$fn\$", filer, re.S).group(1)
for must in ("d.role = 'filer'", "d.token_hash is not null", "d.last_seen is not null", "d.last_seen > d.token_issued_at",
             "interval '30 minutes'", "s.muted", "cfg.remind_hours"):
    assert must in body, f"check_filer_alerts lost: {must}"
assert "revoke all on function public.check_filer_alerts(boolean)" in filer

assert re.search(r"'filer_alerts\.sql',\s*array\['f:check_filer_alerts','w:check_alerts_and_ping/check_filer_alerts'\]", installed), \
    "whats_installed.sql does not list filer_alerts.sql"
print("filer_alerts.sql: wrapper keeps every earlier hook + filer check; whats_installed lists it")
