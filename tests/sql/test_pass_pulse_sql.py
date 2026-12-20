"""sql/pass_pulse.sql, checked as text (the real-Postgres run is test_pass_pulse_pg.mjs): five new nullable columns on noise_passes, the
pass upload keeps every column and the series handling of oct_band_series.sql and adds only the pulse numbers, same grants, the Pi sends
the key names the database reads, and whats_installed knows the file."""
import re
sql = open("/MHNP/src/pass_pulse.sql").read()
code = "\n".join(l for l in sql.splitlines() if not l.lstrip().startswith("--"))
for col, typ in (("pulse_hz", "real"), ("pulse_db", "real"), ("pulse_share", "real"), ("pulse_s", "real"), ("pulse_spec", "jsonb")):
    assert re.search(rf"alter table public\.noise_passes add column if not exists {col}\s+{typ};", code), col
def insert_cols(src, fn):
    body = src[src.index(f"create or replace function public.{fn}"):]
    return {c.strip() for c in re.search(r"insert into public\.\w+ as \w+ \(([^)]*)\)", body).group(1).split(",")}
before = insert_cols(open("/MHNP/src/oct_band_series.sql").read(), "device_push_passes")
after = insert_cols(sql, "device_push_passes")
assert after == before | {"pulse_hz", "pulse_db", "pulse_share", "pulse_s", "pulse_spec"}, after ^ before
# the series part of the old function is kept as it was
old = open("/MHNP/src/oct_band_series.sql").read()
tail = lambda s: s[s.index("-- The band series of each pass"):s.index("return n;")]
assert tail(old) == tail(sql), "the band series handling must be unchanged"
assert "revoke all on function public.device_push_passes(text, jsonb) from public" in code
assert "grant execute on function public.device_push_passes(text, jsonb) to anon, authenticated, service_role" in code
assert "revoke all on function public._clean_pulse_spec(jsonb) from public, anon, authenticated" in code
assert "jsonb_array_length(p_spec) = 57" in code
# the Pi writes the same key names the recordset reads
main = open("/MHNP/src/pulse.py").read()       # the pulse keys are made in pulse.py and put into the pass row by main.py
assert "pulse_mod.analyse" in open("/MHNP/src/main.py").read()
for key in ("pulse_hz", "pulse_db", "pulse_share", "pulse_s", "pulse_spec"):
    assert f'"{key}"' in main, key
    assert re.search(rf"\b{key} (real|jsonb)\b", code), key
wi = open("/MHNP/src/whats_installed.sql").read()
assert "'pass_pulse.sql'" in wi and "w:device_push_passes/pulse_spec" in wi and wi.count("(60,") == 1
print("pass_pulse.sql: five nullable columns, upload keeps every earlier column and the series, same grants, Pi and database use the same keys, listed in whats_installed")
