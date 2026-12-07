"""backup_logins.sql: structure checks (no database needed).

The file makes the two small logins for the nightly backup. These checks keep it honest about the one thing that matters: the
reporter login gets record_backup() and nothing else, no password is ever written into the file, the file is safe to run again,
and whats_installed.sql knows about it.
"""
import re

sql = open("/MHNP/src/backup_logins.sql").read()
installed = open("/MHNP/src/whats_installed.sql").read()
live = "\n".join(l for l in sql.splitlines() if not l.lstrip().startswith("--"))   # the statements that actually run

# safe to run again: the role is only created when missing
assert re.search(r"if not exists \(select 1 from pg_roles where rolname = 'backup_reporter'\)", live), "create role must be guarded"

# the reporter's only grants: usage on the schema, execute on record_backup
grants = re.findall(r"^grant\s+(.+?)\s+to\s+backup_reporter", live, re.M | re.S)
assert sorted(g.split(" on ")[0].strip() for g in grants) == ["execute", "usage"], f"unexpected grants: {grants}"
assert any("record_backup" in g for g in grants), "reporter must be able to call record_backup()"
assert not re.search(r"grant\s+(select|insert|update|delete|all)\b[^;]*backup_reporter", live, re.I), "reporter must not get table rights"
assert "nobypassrls" in live and "nosuperuser" in live and "nocreaterole" in live, "reporter must be created with no special powers"

# the dump login: read-only by construction. It may only be given pg_read_all_data (read) and the read-only session default.
assert re.search(r"create role backup_dump login nosuperuser nocreatedb nocreaterole", live), "dump login must be created with no special powers except bypassrls"
assert re.search(r"grant pg_read_all_data to backup_dump;", live), "dump login needs pg_read_all_data"
assert not re.search(r"grant\b(?!\s+pg_read_all_data)[^;]*\bto\s+backup_dump", live, re.I), "do not hand the dump login any rights beyond pg_read_all_data"
assert not re.search(r"pg_write_all_data|pg_execute_server_program|pg_read_server_files|pg_write_server_files", live), "no write or server-file roles"
assert re.search(r"alter role backup_dump set default_transaction_read_only = on;", live), "dump sessions must start read-only"

# no password anywhere that runs, and the by-hand lines stay commented out
assert not re.search(r"password", live, re.I), "a password step must stay in the commented PASSWORDS block"
assert re.search(r"^--\s+alter role backup_dump\s+with password 'PASTE-FIRST-PASSWORD-HERE';", sql, re.M)
assert re.search(r"^--\s+alter role backup_reporter\s+with password 'PASTE-SECOND-PASSWORD-HERE';", sql, re.M)
assert not re.search(r"password\s+'(?!PASTE-)", sql, re.I), "a real password was written into the file"

# the check at the bottom has one row per promise and all must say ok
assert len(re.findall(r"union all select", sql)) == 8, "the check list changed: update this test too"

# listed in whats_installed
assert "backup_logins.sql" in installed, "add an INFO line for backup_logins.sql to whats_installed.sql"
print("backup_logins.sql: reporter gets record_backup() only; dump login is read-only; no password in the file; listed in whats_installed")
