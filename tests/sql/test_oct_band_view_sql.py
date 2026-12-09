"""sql/oct_band_view.sql, checked as text: one public read-only view and nothing stored (no table, trigger, cache or job), 27 centre
frequencies in order, reads both band columns, refused to the API roles, and whats_installed knows the file."""
import re
sql = open("/MHNP/src/oct_band_view.sql").read()
code = "\n".join(l for l in sql.splitlines() if not l.lstrip().startswith("--"))
assert "create or replace view public.noise_pass_bands" in code and "security_invoker = true" in code
for bad in ("create table", "create trigger", "alter table", "cron.schedule", "create materialized"):
    assert bad not in code.lower(), bad
body = code[code.index("with freq"):code.index("select p.station_id")]
hz = [float(x) for x in re.findall(r"\(\s*\d+,\s*([\d.]+)\)", body)]
assert hz == [20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600, 2000, 2500,
              3150, 4000, 5000, 6300, 8000], hz
assert "p.bands_at_max_dba" in code and "p.bands_at_max_dbc" in code
assert "revoke all on public.noise_pass_bands from public, anon, authenticated" in code
assert "grant select on public.noise_pass_bands to anon, authenticated" in code and "grant all" not in code.lower()
assert "PUBLIC" in sql and "PRIVATE" not in sql
wi = open("/MHNP/src/whats_installed.sql").read()
assert "'oct_band_view.sql'" in wi and "'v:noise_pass_bands'" in wi and "'s:noise_pass_bands'" in wi
assert wi.count("(56,") == 1
print("oct_band_view.sql: one public read-only view, 27 frequencies in order, nothing stored, listed in whats_installed")
