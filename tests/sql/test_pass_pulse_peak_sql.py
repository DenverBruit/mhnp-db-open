"""sql/pass_pulse_peak.sql, checked as text (the real-Postgres run is test_pass_pulse_peak_pg.mjs): one new nullable jsonb column on noise_passes, the
pass upload keeps every column and the series handling of pass_pulse.sql and adds only pulse_peak, same grants, the Pi sends the key the
database reads, and whats_installed knows the file."""
import re
sql = open("/MHNP/src/pass_pulse_peak.sql").read()
code = "\n".join(l for l in sql.splitlines() if not l.lstrip().startswith("--"))
assert re.search(r"alter table public\.noise_passes add column if not exists pulse_peak jsonb;", code)
def insert_cols(src, fn):
    body = src[src.index(f"create or replace function public.{fn}"):]
    return {c.strip() for c in re.search(r"insert into public\.\w+ as \w+ \(([^)]*)\)", body).group(1).split(",")}
before = insert_cols(open("/MHNP/src/pass_pulse.sql").read(), "device_push_passes")
assert insert_cols(sql, "device_push_passes") == before | {"pulse_peak"}
tail = lambda s: s[s.index("-- The band series of each pass"):s.index("return n;")]
assert tail(open("/MHNP/src/pass_pulse.sql").read()) == tail(sql), "the band series handling must be unchanged"
assert "revoke all on function public.device_push_passes(text, jsonb) from public" in code
assert "grant execute on function public.device_push_passes(text, jsonb) to anon, authenticated, service_role" in code
assert "revoke all on function public._clean_pulse_peak(jsonb) from public, anon, authenticated" in code
assert "between 20 and 400" in code
assert "pulse_peak jsonb)" in code
pi = open("/MHNP/src/main.py").read()
assert 'row["pulse_peak"]' in pi and "peak_window" in pi
wi = open("/MHNP/src/whats_installed.sql").read()
assert "'pass_pulse_peak.sql'" in wi and "w:device_push_passes/pulse_peak" in wi and wi.count("(61,") == 1
print("pass_pulse_peak.sql: one nullable column, upload keeps every earlier column and the series, same grants, Pi and database use the same key, listed in whats_installed")
