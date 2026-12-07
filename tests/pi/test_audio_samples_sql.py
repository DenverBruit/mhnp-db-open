import re, sys, types, os, pathlib, tempfile, time
exec(open("/MHNP/tests/pi/test_capture_main.py").read().split("def make_result")[0])      # loads main with the same stubs
sql = open("/MHNP/src/audio_samples.sql").read()
live = "\n".join(re.sub(r"--.*$", "", l) for l in sql.splitlines())
assert live.count("(") == live.count(")") and live.count("'") % 2 == 0
kinds = sorted({x.strip().split()[0].lower() for x in live.split(";") if x.strip()}); print("pasting the whole file runs only:", kinds); assert set(kinds) <= {"create", "alter", "revoke"}, kinds
body = re.search(r"create table if not exists public\.audio_samples \((.*?)\n\);", live, flags=re.S).group(1)
cols = {m.group(1): m.group(2) for m in (re.match(r"\s+(\w+)\s+(\w+)", l) for l in body.split("\n")) if m}
print("columns:", list(cols))
# the rows the monitor sends must fit the table exactly: every key is a column, every required column is sent, types are compatible
import numpy as np, json
src = open("/MHNP/tests/pi/test_capture_main.py").read(); exec("def make_result" + src.split("def make_result")[1].split("ev = lambda")[0])
ev0 = {"ts": "2026-10-03T20:30:05.000+00:00", "epoch": time.time(), "dba": 71.2, "dbc": 88.4, "cls": "LF"}
res, _ = make_result(); row = main.build_audio_sample(ev0, res, "meter-01")
generated = {"id", "created_at"}; required = {c for c, t in cols.items() if c not in generated and "not null" in re.search(rf"\n\s+{c}\s[^\n]*", body).group(0)}
assert set(row) <= set(cols) - generated, set(row) - set(cols); assert required <= set(row), required - set(row)
for k, v in row.items():
    t = cols[k]
    ok = (t == "text" and isinstance(v, str)) or (t == "timestamptz" and isinstance(v, str)) or (t == "real" and isinstance(v, (int, float))) or (t == "integer" and isinstance(v, int) and not isinstance(v, bool)) or (t == "jsonb" and isinstance(v, (dict, list)))
    assert ok, (k, t, type(v))
assert row["feature_kind"] in ("embedding", "scores") and "check (feature_kind in ('embedding', 'scores'))" in sql
print("row keys vs table: every key the monitor sends is a column; every required column is sent; the value types fit")
# the explicit limit on the export, and the cleanup being a manual step
assert "limit 5000;" in sql and "--   delete from public.audio_samples;" in sql and "delete from" not in live
assert sql.count("--   select") >= 2 and "Download CSV" in sql
assert "low-frequency fingerprint" in sql and "about 7 KB" in sql and '"lowfreq": {...}' in sql, "the file says what the fingerprint is and the new size"
assert len(row["features"]["lowfreq"]["third_db"]) == 27, "the table needs no new column for it"
print("export has an explicit limit; clearing the table is a commented step")
print("ALL AUDIO SAMPLES SQL CHECKS OK")
