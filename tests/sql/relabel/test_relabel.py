import sqlite3, re
exec(open("/MHNP/tests/sql/relabel/stmts.py").read())
sql = open("/MHNP/src/event_class_relabel.sql").read()
assert PREVIEW in sql, "preview"
assert "\n".join("--   " + l for l in RELABEL.splitlines()) in sql, "the relabel statement is in the file, as a commented step"
assert ("--   " + BACKUP) in sql and ("--   " + UNDO) in sql
exec(open("/MHNP/tests/sql/stmts2.py").read())     # the retention trim, to check how demoted rows are treated by it

def lite(q): return q.replace("public.", "").replace("greatest(", "max(").replace("is distinct from", "is not").replace("noise_logs n\n", "noise_logs AS n\n")
db = sqlite3.connect(":memory:")
db.execute('create table noise_logs (id integer primary key, "timestamp" text, dba real, dbc real, delta real generated always as (case when dbc > 0 then dbc - dba end) stored, event_class text, event_class_v1 text, is_siren integer default 0, is_exceedance integer default 0)')
rows = [  # name, dba, dbc, old class, expected new class under the 15 dB rule
 ("A, small gap",           88, 92, "A",    "A"),
 ("A_LF gap 12 -> A",       90, 102, "A_LF", "A"),
 ("A_LF gap exactly 15 -> A", 90, 105, "A_LF", "A"),
 ("A_LF gap 15.1 stays",    90, 105.1, "A_LF", "A_LF"),
 ("A_LF gap 25 stays",      95, 120, "A_LF", "A_LF"),
 ("LF gap 11 stops",        80, 91, "LF",   None),
 ("LF gap exactly 15 stops", 78, 93, "LF",  None),
 ("LF gap 15.1 stays",      78, 93.1, "LF", "LF"),
 ("LF gap 22 stays",        70, 92, "LF",   "LF"),
 ("LF, dBC missing",        80, 0, "LF",    None),
 ("A, dBC missing",         86, 0, "A",     "A"),
 ("A at exactly 85 dBA",    85, 90, "A",    "A"),
 ("siren, A_LF gap 12",     92, 104, "A_LF", "A"),
 ("ordinary reading",       60, 75, None,   None),
]
for i, (n, dba, dbc, old, new) in enumerate(rows, 1):
    db.execute('insert into noise_logs (id, "timestamp", dba, dbc, event_class, is_siren, is_exceedance) values (?,?,?,?,?,?,?)', (i, f"2026-10-0{1 + i % 3} 12:00:00", dba, dbc, old, 1 if "siren" in n else 0, 1 if old else 0))
db.commit()
exp = {i: r[4] for i, r in enumerate(rows, 1)}; names = {i: r[0] for i, r in enumerate(rows, 1)}

# 1) the preview says what the update will do
pv = {(a, b): c for a, b, c in db.execute(lite(PREVIEW)).fetchall()}
assert pv[("A_LF", "A")] == 3 and pv[("A_LF", "A_LF")] == 2 and pv[("LF", "(stops counting)")] == 3 and pv[("LF", "LF")] == 2 and pv[("A", "A")] == 3, pv
print("preview:", {f"{a} -> {b}": c for (a, b), c in sorted(pv.items())})

# 2) backup, then relabel
db.execute("alter table noise_logs add column if not exists event_class_v1 text") if False else None
db.execute(lite(BACKUP)); db.commit()
orig = dict(db.execute("select id, event_class_v1 from noise_logs").fetchall())
assert all(orig[i] == rows[i - 1][3] for i in orig), "every event's original class is remembered; ordinary readings have none"
db.execute(lite(RELABEL)); db.commit()
got = dict(db.execute("select id, event_class from noise_logs").fetchall())
bad = [(names[i], got[i], exp[i]) for i in exp if got[i] != exp[i]]
assert not bad, bad
print("relabel: all", len(rows), "test rows end up with the class the 15 dB rule gives; ordinary readings are untouched")

# 3) safe to repeat, and the backup is never overwritten
db.execute(lite(BACKUP)); db.execute(lite(RELABEL)); db.commit()
assert dict(db.execute("select id, event_class from noise_logs").fetchall()) == got and dict(db.execute("select id, event_class_v1 from noise_logs").fetchall()) == orig, "repeating changes nothing"
before = db.total_changes; db.execute(lite(RELABEL)); db.commit(); assert db.total_changes - before == 0, "a second run touches no rows"   # (Python reports rowcount -1 for statements that begin with WITH, so count changes instead)
pv2 = {(a, b): c for a, b, c in db.execute(lite(PREVIEW)).fetchall()}; assert all(a == b for (a, b) in pv2), pv2
print("repeat: running it again touches nothing, and the preview then shows every class unchanged")

# 4) a new event that arrives from a Pi still on the old rule is fixed by running it again
db.execute('insert into noise_logs (id, "timestamp", dba, dbc, event_class) values (100, "2026-10-04 08:00:00", 82, 94, "LF")'); db.execute(lite(BACKUP)); db.commit()
before = db.total_changes; db.execute(lite(RELABEL)); db.commit(); assert db.total_changes - before == 1 and db.execute("select event_class from noise_logs where id=100").fetchone()[0] is None
print("late arrival: an event from a Pi that is still on the old rule is corrected by the next run")

# 5) undo restores the original classes
db.execute(lite(UNDO)); db.commit()
assert dict(db.execute("select id, event_class from noise_logs").fetchall()) == orig | {100: "LF"}, "undo restores the original classes"
print("undo: restores every original class")

# 6) what the nightly trim does with demoted rows. It only deletes rows that are not events AND whose is_exceedance is not true, so the
#    result depends on Step 5 (is_exceedance following the class when it is an ordinary column; a generated one follows dBA by itself).
def lite_prune(q): return q.replace("public.", "").replace("ctid", "rowid").replace("p_legacy_dba", "85").replace("p_batch", "1000000").replace("now() - make_interval(hours => greatest(p_keep_hours, 48))", "'2030-01-01'")
db.execute(lite(RELABEL)); db.commit()
def trimmed(with_step5):
    c = sqlite3.connect(":memory:"); db.backup(c)
    if with_step5: c.execute("update noise_logs set is_exceedance = (event_class is not null) where is_exceedance is not (event_class is not null)")
    c.execute(lite_prune(PRUNE_STMT)); c.commit()
    left = {i for (i,) in c.execute("select id from noise_logs")}; return {i for i in list(exp) + [100] if i not in left}
ordinary = {i for i, r in enumerate(rows, 1) if not r[3]}; demoted = {i for i, r in enumerate(rows, 1) if r[3] and exp[i] is None}
assert trimmed(True) == ordinary | demoted | {100}, trimmed(True)
assert trimmed(False) == ordinary | {100}, "without Step 5 on an ordinary is_exceedance column, demoted rows are simply kept (the safe direction)"
kept = sorted(names[i] for i in exp if i not in trimmed(True))
assert all(exp[i] is not None for i in exp if i not in trimmed(True))
print("trim: with Step 5 the", len(demoted), "demoted rows and the ordinary readings are eligible for deletion; without it the demoted rows stay. Every remaining event is kept:", kept)

# 7) the file itself
live = "\n".join(re.sub(r"--.*$", "", l) for l in sql.splitlines())
assert live.count("(") == live.count(")") and live.count("'") % 2 == 0
stmts = [x.strip().split()[0].lower() for x in live.split(";") if x.strip()]
assert stmts == ["with"], stmts
print("pasting the whole file runs only the read-only preview:", stmts)
assert "15" in sql and " 10 " not in re.sub(r"--.*?(was 10|from 10|gap 10|10 or less|over 10|gap over 10)[^\n]*", "", live)
assert "READ THIS ONCE" in sql and "72 hours" in sql
print("ALL RELABEL LOGIC OK")
