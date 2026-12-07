import sqlite3, re, datetime as dt
exec(open("/MHNP/tests/sql/contact_alert/stmts.py").read())
sql = open("/MHNP/src/new_contact_alert.sql").read()
assert COUNT_Q in sql and LINES_Q in sql, "the tested statements are the ones in the file"

# ---- the "which contacts are new" query and the bookmark, run through SQLite with only the Postgres-specific bits translated
def lite(q): return q.replace("public.", "").replace("cfg.contacts_seen_at", ":seen")
fmt = lambda t: t.strftime("%Y-%m-%d %H:%M:%S"); T0 = dt.datetime(2026, 10, 3, 12, 0, 0); MIN = dt.timedelta(minutes=1)
def fresh(installed_at):
    db = sqlite3.connect(":memory:"); db.executescript("create table contacts (id integer primary key, created_at text, name text); create table alert_settings (id integer primary key, contacts_seen_at text);")
    db.execute("insert into alert_settings values (1, ?)", (fmt(installed_at),)); db.commit(); return db
def add(db, when, name="Someone"): db.execute("insert into contacts (created_at, name) values (?,?)", (fmt(when), name)); db.commit()
def check(db, send_ok=True):                       # the same control flow as check_new_contacts
    seen = db.execute("select contacts_seen_at from alert_settings where id = 1").fetchone()[0]
    n, newest = db.execute(lite(COUNT_Q), {"seen": seen}).fetchone()
    if n == 0: return ("none", 0)
    if send_ok: db.execute("update alert_settings set contacts_seen_at = ? where id = 1", (newest,)); db.commit(); return ("sent", n)
    return ("failed", n)

db = fresh(T0)
for k in range(3): add(db, T0 - (k + 1) * 60 * MIN)                      # three old contacts from before the install
assert check(db) == ("none", 0), "installing does not announce history"
add(db, T0 + 2 * MIN, "Ada"); assert check(db) == ("sent", 1)
assert check(db) == ("none", 0), "announced once, not again"
for k in range(7): add(db, T0 + (10 + k) * MIN)
assert check(db) == ("sent", 7), "a burst is one message about seven contacts"
assert check(db) == ("none", 0)
add(db, T0 + 30 * MIN); add(db, T0 + 31 * MIN)
assert check(db, send_ok=False) == ("failed", 2), "paused or failing: nothing is marked as announced"
add(db, T0 + 35 * MIN); assert check(db, send_ok=False) == ("failed", 3), "the missed contacts are still waiting, plus the new one"
assert check(db, send_ok=True) == ("sent", 3), "and they all go out once sending works"
assert check(db) == ("none", 0)
edge = fresh(T0); add(edge, T0); assert check(edge) == ("none", 0), "a contact stamped exactly at the bookmark is not new (strictly later only)"
print("bookmark logic: history is not announced, each contact is announced once, bursts are one message, failures are retried with nothing lost")

# ---- what the message may contain: privacy and safety, read from the SQL itself
fn = re.search(r"create or replace function public\.check_new_contacts.*?\$fn\$.*?\$fn\$", sql, flags=re.S).group(0)
code = "\n".join(re.sub(r"--.*$", "", l) for l in fn.splitlines())
for private in ("c.email", "c.noise_location", "c.neighborhood", "c.share_ok"): assert private not in code, f"{private} must not be sent to a chat app"
msg_uses = re.findall(r"c\.message\b[^,\n]*", code); assert all(("is not null" in m or "<> ''" in m) for m in msg_uses) and len(msg_uses) == 1, msg_uses
assert "translate(regexp_replace(c.name, '\\s+', ' ', 'g'), '<>@*_`[]', '')" in code and "left(" in code, "names are cleaned of mention and formatting characters, whitespace is collapsed and the length is capped"
assert "limit 5" in code and "v_n > 5" in code, "at most five are listed, with a count of the rest"
assert "public.send_alert(v_title, v_body, true)" in code and "contacts_seen_at = v_newest" in code
assert code.index("public.send_alert") < code.index("update public.alert_settings set contacts_seen_at"), "the bookmark moves only after sending"
assert "if v_sent then" in code, "...and only if the send was handed over"
assert "if p_dry_run then" in code and code.index("if p_dry_run then") < code.index("public.send_alert"), "a dry run returns before anything is sent or saved"
print("message: name, district, interests, newsletter and a 'wrote a message' flag only; no email, location or message text")

# ---- the file as a whole
live = "\n".join(re.sub(r"--.*$", "", l) for l in sql.splitlines())
assert live.count("(") == live.count(")") and live.count("$fn$") == 2
body = re.sub(r"\$fn\$.*?\$fn\$", "$B$", live, flags=re.S); assert body.count("'") % 2 == 0
kinds = sorted({x.strip().split()[0].lower() for x in body.split(";") if x.strip()}); print("pasting the whole file runs these kinds of statements:", kinds)
assert set(kinds) <= {"alter", "create", "revoke"}, kinds
assert "cron.schedule" not in live and "--   select cron.schedule('new-contact-alert', '*/5 * * * *', 'select public.check_new_contacts()');" in sql, "scheduling is a commented step"
assert "alter table public.alert_settings add column if not exists contacts_seen_at timestamptz not null default now();" in sql
assert "revoke all on function public.check_new_contacts(boolean) from public, anon, authenticated;" in sql
cfg_cols = {"enabled", "kind", "url", "topic", "token", "contacts_seen_at"}
assert set(re.findall(r"\bcfg\.(\w+)", code)) <= cfg_cols | {"contacts_seen_at"}, set(re.findall(r"\bcfg\.(\w+)", code))
contacts_cols = set(re.findall(r"\bc\.(\w+)", code)); real = {"created_at", "name", "email", "council_district", "neighborhood", "noise_location", "message", "newsletter", "volunteer_interests", "share_ok", "form_version"}
assert contacts_cols <= real, contacts_cols - real
print("every contacts column the function reads exists in contacts_table.sql:", sorted(contacts_cols))
print("ALL CONTACT ALERT LOGIC OK")
