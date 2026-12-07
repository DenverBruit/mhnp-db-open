import sqlite3, re, datetime as dt
exec(open("/MHNP/tests/sql/alerts/stmts.py").read())
setup = open("/MHNP/src/quiet_pi_alerts.sql").read()
sched = open("/MHNP/src/quiet_pi_alerts_schedule.sql").read()
for name, st in (("decision query", DECIDE), ("status-to-store expression", STORE_EXPR), ("state upsert", UPSERT)):
    assert st in setup, f"the tested {name} is the one in the file"

def lite(sql):
    sql = sql.replace("public.", "")
    sql = sql.replace("now() - make_interval(mins => cfg.quiet_minutes)", "datetime(:now, '-' || :quiet || ' minutes')")
    sql = sql.replace("now() - make_interval(hours => cfg.remind_hours)", "datetime(:now, '-' || :remind || ' hours')")
    sql = sql.replace("pg_database_size(current_database()) > cfg.db_limit_mb::bigint * 1048576", ":db_bytes > :limit_mb * 1048576")
    sql = sql.replace("s.is_active is true", "s.is_active = 1").replace("coalesce(s.muted, false)", "coalesce(s.muted, 0)")
    sql = sql.replace("r.alert_key", ":key").replace("v_store", ":store").replace("v_sent", ":sent").replace("now()", ":now").replace("is distinct from", "is not")
    sql = sql.replace("r.action", ":action").replace("r.old_status", ":old").replace("r.new_status", ":new")
    return sql

fmt = lambda t: t.strftime("%Y-%m-%d %H:%M:%S")
T0 = dt.datetime(2026, 10, 2, 12, 0, 0); MIN = dt.timedelta(minutes=1)
def fresh():
    db = sqlite3.connect(":memory:"); db.row_factory = sqlite3.Row
    db.executescript("""create table stations (id text primary key, name text, is_active integer);
        create table devices (hardware_serial text, station_id text, last_seen text);
        create table noise_logs (station_id text, "timestamp" text);
        create table alert_state (alert_key text primary key, status text not null, since text not null default '2000-01-01 00:00:00', last_notified text, muted integer not null default 0);""")
    return db
def station(db, sid, name="Station", active=1, reading_ago=None, checkin_ago=None, devices=1, now=T0):
    db.execute("insert into stations values (?,?,?)", (sid, name, active))
    for k in range(devices):
        ago = checkin_ago if k == 0 else (checkin_ago + 500 if checkin_ago is not None else None)
        db.execute("insert into devices values (?,?,?)", (f"serial-{sid}-{k}", sid, fmt(now - ago * MIN) if ago is not None else None))
    if reading_ago is not None: db.execute('insert into noise_logs values (?,?)', (sid, fmt(now - reading_ago * MIN)))
    db.commit()
def tick(db, now, quiet=20, remind=24, limit_mb=400, db_mb=22, send_ok=True):
    p = {"now": fmt(now), "quiet": quiet, "remind": remind, "limit_mb": limit_mb, "db_bytes": db_mb * 1048576}
    out = {}
    for r in db.execute(lite(DECIDE), p).fetchall():
        r = dict(r); sent = 1 if (r["action"] != "none" and send_ok) else 0
        store = db.execute("select " + lite(STORE_EXPR), {"action": r["action"], "sent": sent, "old": r["old_status"], "new": r["new_status"]}).fetchone()[0]
        db.execute(lite(UPSERT), {"key": r["alert_key"], "store": store, "sent": sent, "now": fmt(now)}); db.commit()
        out[r["alert_key"]] = r
    return out

# ---- 1. what counts as quiet, and why
db = fresh(); station(db, "meter-01", "Federal Blvd Monitor", reading_ago=0.1, checkin_ago=0.5); station(db, "meter-02", "Sheridan", reading_ago=30, checkin_ago=30); station(db, "meter-03", "Colfax", reading_ago=30, checkin_ago=1)
o = tick(db, T0)
assert o["station:meter-01"]["new_status"] == "ok" and o["station:meter-01"]["action"] == "none", "a healthy station on the first run says nothing"
assert o["station:meter-02"]["new_status"] == "problem" and o["station:meter-02"]["cause"] == "offline" and o["station:meter-02"]["action"] == "problem", "no readings and no check-ins: the Pi is offline"
assert o["station:meter-03"]["new_status"] == "problem" and o["station:meter-03"]["cause"] == "sensor" and o["station:meter-03"]["action"] == "problem", "check-ins fresh but no readings: the sensor is silent"
assert o["station:meter-01"]["label"] == "Federal Blvd Monitor" and o["database_size"]["new_status"] == "ok" and o["database_size"]["action"] == "none"
print("1. healthy stays silent; a Pi that vanished reads 'offline'; a Pi that checks in without readings reads 'sensor'")
for ago, want in ((19.9, "ok"), (20, "ok"), (20.5, "problem"), (21, "problem")):
    d = fresh(); station(d, "m", reading_ago=ago, checkin_ago=0.2); assert tick(d, T0)["station:m"]["new_status"] == want, (ago, want)
d = fresh(); station(d, "m", reading_ago=None, checkin_ago=0.2); r = tick(d, T0)["station:m"]; assert r["new_status"] == "problem" and r["cause"] == "sensor" and r["last_reading"] is None
d = fresh(); station(d, "m", reading_ago=None, checkin_ago=None); r = tick(d, T0)["station:m"]; assert r["new_status"] == "problem" and r["cause"] == "offline"
print("   the 20-minute line is where it should be, and a station that never sent anything is flagged either way")

# ---- 2. who is watched
db = fresh(); station(db, "on", reading_ago=1, checkin_ago=1); station(db, "off", active=0, reading_ago=999, checkin_ago=999)
db.execute("insert into stations values ('planned', 'Planned', 1)")
station(db, "twin", reading_ago=1, checkin_ago=1, devices=2); db.execute("insert into stations values ('nameless', null, 1)"); db.execute("insert into devices values ('s9', 'nameless', ?)", (fmt(T0),)); db.commit()
o = tick(db, T0)
assert set(o) == {"station:on", "station:twin", "station:nameless", "database_size"}, set(o)
assert o["station:nameless"]["label"] == "nameless" and o["station:twin"]["last_checkin"] == fmt(T0 - 1 * MIN), "the newest check-in of several devices is used"
print("2. inactive stations and stations with no Pi assigned are left alone; a missing name falls back to the id")

# ---- 3. a station's life over time: one message when it breaks, one reminder a day, one when it recovers
db = fresh(); station(db, "meter-01", "Federal Blvd Monitor", reading_ago=0.1, checkin_ago=0.1)
def set_state(db, reading_ago, checkin_ago, now):
    db.execute("delete from noise_logs"); db.execute("delete from devices")
    if reading_ago is not None: db.execute('insert into noise_logs values (?,?)', ("meter-01", fmt(now - reading_ago * MIN)))
    db.execute("insert into devices values ('s', 'meter-01', ?)", (fmt(now - checkin_ago * MIN) if checkin_ago is not None else None,)); db.commit()
log = []
def run(now, reading_ago, checkin_ago, **kw):
    set_state(db, reading_ago, checkin_ago, now); o = tick(db, now, **kw); log.append((fmt(now), o["station:meter-01"]["action"])); return o["station:meter-01"]
r = run(T0, 0.1, 0.1); assert r["action"] == "none"
r = run(T0 + 10 * MIN, 25, 25); assert r["action"] == "problem" and r["cause"] == "offline"
r = run(T0 + 20 * MIN, 35, 35); assert r["action"] == "none", "no repeat on the next check"
r = run(T0 + 12 * 60 * MIN, 720, 720); assert r["action"] == "none", "still quiet 12 hours later: no spam"
r = run(T0 + 23 * 60 * MIN, 22 * 60, 22 * 60); assert r["action"] == "none", "23 hours after the first message: not yet"
r = run(T0 + (24 * 60 + 11) * MIN, 24 * 60, 24 * 60); assert r["action"] == "reminder" and r["since"] == fmt(T0 + 10 * MIN), "a reminder after 24 hours, with the original start time"
r = run(T0 + (24 * 60 + 21) * MIN, 24 * 60 + 10, 24 * 60 + 10); assert r["action"] == "none", "and then quiet again for a day"
r = run(T0 + (24 * 60 + 31) * MIN, 0.2, 0.2); assert r["action"] == "recovered"
r = run(T0 + (24 * 60 + 41) * MIN, 0.2, 0.2); assert r["action"] == "none"
r = run(T0 + (24 * 60 + 51) * MIN, 30, 0.2); assert r["action"] == "problem" and r["cause"] == "sensor", "a second outage gets a fresh message (this time the sensor)"
print("3. life cycle:", [a for _, a in log])

# ---- 4. a message that could not be handed over is retried, not forgotten
db = fresh(); station(db, "m", reading_ago=45, checkin_ago=45)
a1 = tick(db, T0, send_ok=False)["station:m"]; assert a1["action"] == "problem"
assert db.execute("select status from alert_state where alert_key='station:m'").fetchone()[0] == "ok", "status is not advanced when the message failed"
a2 = tick(db, T0 + 10 * MIN, send_ok=False)["station:m"]; assert a2["action"] == "problem", "tried again"
a3 = tick(db, T0 + 20 * MIN, send_ok=True)["station:m"]; assert a3["action"] == "problem"
a4 = tick(db, T0 + 30 * MIN)["station:m"]; assert a4["action"] == "none", "once it went through, no more"
db.execute("delete from noise_logs"); db.execute("insert into noise_logs values ('m', ?)", (fmt(T0 + 39 * MIN),)); db.commit()
b1 = tick(db, T0 + 40 * MIN, send_ok=False)["station:m"]; assert b1["action"] == "recovered" and db.execute("select status from alert_state where alert_key='station:m'").fetchone()[0] == "problem", "a failed 'back online' keeps the problem status"
b2 = tick(db, T0 + 50 * MIN, send_ok=True)["station:m"]; assert b2["action"] == "recovered"
db.execute("insert into noise_logs values ('m', ?)", (fmt(T0 + 59 * MIN),)); db.commit()   # readings keep arriving (my single test reading would be 21 minutes old by now)
b3 = tick(db, T0 + 60 * MIN)["station:m"]; assert b3["action"] == "none"
print("4. a message that fails to send is retried until it goes through, in both directions")

# ---- 5. muting
db = fresh(); station(db, "m", reading_ago=999, checkin_ago=999); db.execute("insert into alert_state (alert_key, status, muted) values ('station:m', 'ok', 1)"); db.commit()
assert tick(db, T0)["station:m"]["action"] == "none" and db.execute("select status from alert_state where alert_key='station:m'").fetchone()[0] == "problem", "muted: silent, but the status is still tracked"
assert tick(db, T0 + 10 * MIN)["station:m"]["action"] == "none"
db.execute("update alert_state set muted = 0"); db.commit()
r = tick(db, T0 + 20 * MIN)["station:m"]; assert r["action"] == "reminder", "unmuted while still down: you hear about it (as a reminder, since it was already known to be down)"
db2 = fresh(); station(db2, "m", reading_ago=999, checkin_ago=999); db2.execute("insert into alert_state (alert_key, status, muted) values ('station:m', 'ok', 1)"); db2.commit()
tick(db2, T0); db2.execute("delete from noise_logs"); db2.execute("insert into noise_logs values ('m', ?)", (fmt(T0 + 59 * MIN),)); db2.commit()
assert tick(db2, T0 + 60 * MIN)["station:m"]["action"] == "none", "a muted station that recovers is silent too"
print("5. muting silences a station, keeps tracking it, and un-muting a station that is still down brings the news")

# ---- 6. database size
db = fresh()
assert tick(db, T0, db_mb=22)["database_size"]["action"] == "none"
assert tick(db, T0 + 10 * MIN, db_mb=401)["database_size"]["action"] == "problem"
assert tick(db, T0 + 20 * MIN, db_mb=420)["database_size"]["action"] == "none"
assert tick(db, T0 + (24 * 60 + 25) * MIN, db_mb=430)["database_size"]["action"] == "reminder"
assert tick(db, T0 + (24 * 60 + 35) * MIN, db_mb=90)["database_size"]["action"] == "recovered"
d = fresh(); assert tick(d, T0, db_mb=450)["database_size"]["action"] == "problem", "already over the line on the first run"
d = fresh(); assert tick(d, T0, db_mb=400)["database_size"]["new_status"] == "ok" and tick(d, T0, db_mb=400.1)["database_size"]["new_status"] == "problem"
print("6. database size: warns once over 400 MB, one reminder a day, one all-clear")

# ---- 7. the knobs
db = fresh(); station(db, "m", reading_ago=25, checkin_ago=0.1)
assert tick(db, T0, quiet=30)["station:m"]["new_status"] == "ok" and tick(fresh() if False else db, T0, quiet=10)["station:m"]["new_status"] == "problem"
d = fresh(); station(d, "m", reading_ago=0.5, checkin_ago=0.5); assert tick(d, T0, quiet=0)["station:m"]["action"] == "problem", "quiet_minutes = 0 is the fire drill: everything looks quiet"
assert tick(d, T0 + 5 * MIN, quiet=20)["station:m"]["action"] == "recovered", "and putting it back sends the all-clear"
print("7. quiet_minutes changes the line; 0 makes the fire drill work in both directions")

# ---- static checks of the SQL files
live = lambda s: "\n".join(re.sub(r"--.*$", "", l) for l in s.splitlines())
for name, s in (("setup", setup), ("schedule", sched)):
    c = live(s); assert c.count("(") == c.count(")"), name + ": parentheses"; assert all(c.count(f"${t}$") % 2 == 0 for t in ("f", "fn", "do")), name + ": dollar quotes"
    body = re.sub(r"\$(f|fn|do)\$.*?\$\1\$", "$B$", c, flags=re.S); assert body.count("'") % 2 == 0, name + ": single quotes outside bodies"
assert "E'\\n'" in setup and "Pi''s" in setup
c = live(setup); outside = re.sub(r"\$(f|fn)\$.*?\$\1\$", "$B$", c, flags=re.S)
stmts = [x.strip().split()[0].lower() for x in outside.split(";") if x.strip()]
print("setup file runs these kinds of statements when pasted whole:", sorted(set(stmts)))
assert set(stmts) <= {"create", "alter", "revoke", "insert"}, set(stmts)
assert "cron.schedule" not in c and not re.search(r"(?m)^\s*select public\.(check_alerts|send_alert)", c), "pasting the setup file sends nothing and schedules nothing"
assert len(re.findall(r"(?m)^insert into", outside)) == 1, "the only data written is the settings row"
assert "cron.schedule('quiet-pi-alerts', '*/10 * * * *', 'select public.check_alerts()')" in sched and live(sched).count("delete") == 0
# every field the function reads exists
fn = re.search(r"create or replace function public\.check_alerts.*?\$fn\$.*?\$fn\$", setup, flags=re.S).group(0)
cols = {"alert_key", "label", "last_reading", "last_checkin", "new_status", "cause", "old_status", "since", "muted", "action"}
used = set(re.findall(r"\br\.(\w+)", fn)); assert used <= cols, used - cols
settings_cols = set(re.findall(r"(?m)^  (\w+)\s+(?:integer|boolean|text)", setup[setup.index("create table if not exists public.alert_settings"): setup.index("create table if not exists public.alert_state")]))
settings_cols |= set(re.findall(r"public\.alert_settings add column if not exists (\w+)", setup))
cfg_used = set(re.findall(r"\bcfg\.(\w+)", setup)); assert cfg_used <= settings_cols, cfg_used - settings_cols
# every format() has as many arguments as placeholders
def split_top(s):
    parts, depth, cur, q = [], 0, "", False
    for ch in s:
        if ch == "'": q = not q
        if not q:
            if ch == "(": depth += 1
            if ch == ")": depth -= 1
            if ch == "," and depth == 0: parts.append(cur); cur = ""; continue
        cur += ch
    return parts + [cur]
n = 0
for m in re.finditer(r"format\(", fn):
    i = m.end(); depth = 1; q = False; j = i
    while depth:
        ch = fn[j]
        if ch == "'": q = not q
        if not q: depth += (ch == "(") - (ch == ")")
        j += 1
    parts = split_top(fn[i:j - 1]); assert parts[0].count("%s") == len(parts) - 1, (parts[0][:60], len(parts) - 1); n += 1
print(f"{n} format() calls: each has as many arguments as %s placeholders")
# ---- the sender: JSON body, optional bearer token, errors kept
send = re.search(r"create or replace function public\.send_alert.*?\$fn\$.*?\$fn\$", setup, flags=re.S).group(0)
assert "p_message::jsonb" not in send and "::jsonb" not in send.replace("jsonb_build", ""), "a plain-text message is never cast to json"
assert "'Content-Type', 'application/json'" in send and "'Bearer ' || cfg.token" in send and "cfg.token is not null" in send
assert send.count("Authorization") == 1 and send.index("Authorization") < send.index("elsif cfg.kind = 'discord'"), "the token is only used for ntfy"
for key in ("'topic', cfg.topic", "'title', p_title", "'message', p_message", "'priority'", "'tags'"): assert key in send, key
assert "url     := cfg.url," in send and "cfg.url || '/'" not in send, "posted to the server address, not to /topic"
assert "last_error = left(sqlerrm, 500)" in send and "last_error = null" in send and "return false;" in send
for col in ("token", "last_error", "last_error_at"): assert f"alert_settings add column if not exists {col}" in setup, col
assert setup.index("add column if not exists token") < setup.index("create or replace function public.send_alert"), "columns exist before the function that uses them"
assert "select last_error, last_error_at from public.alert_settings;" in setup and "net._http_response" in setup
print("sender: JSON to the server address, token only for ntfy, errors are saved where you can read them")
# ---- Telegram and the channel guidance
assert "check (kind in ('ntfy', 'discord', 'slack', 'telegram'))" in setup and "drop constraint if exists alert_settings_kind_check" in setup
assert setup.index("drop constraint if exists alert_settings_kind_check") < setup.index("create or replace function public.send_alert"), "the wider list of kinds exists before the sender"
tg = re.search(r"elsif cfg\.kind = 'telegram' then.*?elsif cfg\.kind = 'discord'", send, flags=re.S).group(0)
assert "url  := 'https://api.telegram.org/bot' || cfg.token || '/sendMessage'" in tg and "'chat_id', cfg.topic" in tg and "'text', p_title || E'\\n' || p_message" in tg and "'disable_notification', not p_urgent" in tg
assert "cfg.token is null" in tg and "cfg.topic is null" in tg and "raise exception" in tg, "a missing token or chat id is reported, not sent"
assert "Authorization" not in tg, "the Telegram token travels in the address, as Telegram requires, and not as a header"
for kind in ("ntfy", "telegram", "discord"): assert f"cfg.kind = '{kind}'" in send
assert "Telegram (free, reliable push to your phone: recommended)" in setup and "@BotFather" in setup and "/getUpdates" in setup and "kind = 'telegram', token = " in setup
assert "429 daily message" in setup and "quota reached" in setup and "per IP address" in setup, "the file explains why ntfy is not the default"
assert '"chat":{"id":NUMBER}' in setup, "the chat-id hint reads correctly"
assert "E'" + chr(92) + "n'" in setup and "E'" + chr(92) + chr(92) + "n'" not in setup, "newline escapes are single-backslash"
print("telegram: bot token and chat id are checked, the message goes as JSON, urgent ones buzz and the rest arrive silently")
print("ALL ALERT LOGIC OK")
