"""backup_alerts.sql: structure checks (no database needed).

check_backup_alerts reads backup_status (admin_health.sql) and raises a problem when the last attempt failed or the last good
backup is over 36 hours old. These checks make sure the file keeps that rule, the reminder / recovery / mute handling and the
silence before the first check-in, that its copy of the 10-minute job's wrapper (check_alerts_and_ping) keeps every hook the
newest earlier copy (filer_alerts.sql) has, that filer_alerts.sql's own copy also runs the backup check (so re-running the filer
file does not switch it off), and that whats_installed lists the file.
"""
import re

backup = open("/MHNP/src/backup_alerts.sql").read()
filer = open("/MHNP/src/filer_alerts.sql").read()
installed = open("/MHNP/src/whats_installed.sql").read()


def wrapper(sql):
    m = re.search(r"create or replace function public\.check_alerts_and_ping\(\).*?\$fn\$(.*?)\$fn\$", sql, re.S)
    assert m, "no check_alerts_and_ping in file"
    return m.group(1)


def hooks(body):
    return set(re.findall(r"to_regprocedure\('public\.(\w+)\(boolean\)'\)", body)) | set(re.findall(r"perform \* from public\.(\w+)\(\)", body))


new, old, filer_new = wrapper(backup), wrapper(filer), wrapper(filer)
missing = hooks(old) - hooks(new) - {"check_backup_alerts"}
assert not missing, f"backup_alerts.sql's wrapper drops: {missing}"
for w, name in ((new, "backup_alerts.sql"), (filer_new, "filer_alerts.sql")):
    assert "check_backup_alerts" in hooks(w), f"{name}'s wrapper does not run check_backup_alerts"
    assert re.search(r"begin\s+perform public\.check_backup_alerts\(\);\s+exception when others", w), f"{name}: backup check has no error guard"
    assert "heartbeat_url" in w and "net.http_get" in w and "/fail" in w, f"{name}: heartbeat ping lost"

body = re.search(r"function public\.check_backup_alerts.*?\$fn\$(.*?)\$fn\$", backup, re.S).group(1)
for must in ("from public.backup_status", "interval '36 hours'", "b.last_ok is true", "b.last_ok_at >= now() - v_stale",
             "if not found then return 0", "'backup'", "s.muted", "cfg.remind_hours", "public.send_alert(", "p_dry_run",
             "'recovered'", "'reminder'"):
    assert must in body, f"check_backup_alerts lost: {must}"
assert "revoke all on function public.check_backup_alerts(boolean)" in backup

assert re.search(r"'backup_alerts\.sql',\s*array\['f:check_backup_alerts','w:check_alerts_and_ping/check_backup_alerts'\]", installed), \
    "whats_installed.sql does not list backup_alerts.sql"
print("backup_alerts.sql: 36 h / failed rule, silent before first check-in, wrapper keeps every hook (filer_alerts.sql too); whats_installed lists it")
