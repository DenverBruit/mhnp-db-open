"""sql/oct_band_shapes.sql, checked as text: one read-only function and nothing stored, 27 centre frequencies in order, the three
groups and their order, the 20-pass floor, granted to the API roles, and whats_installed knows the file."""
import re
sql = open("/MHNP/src/oct_band_shapes.sql").read()
code = "\n".join(l for l in sql.splitlines() if not l.lstrip().startswith("--"))
low = code.lower()
assert "create or replace function public.band_shapes(p_days int default 90)" in code and "stable" in low
for bad in ("create table", "create trigger", "alter table", "cron.schedule", "create materialized", "security definer", "insert ", "update ", "delete "):
    assert bad not in low, bad
body = code[code.index("with freq"):code.index("grouped as")]
hz = [float(x) for x in re.findall(r"\(\s*\d+,\s*([\d.]+)\)", body)]
assert hz == [20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600, 2000, 2500,
              3150, 4000, 5000, 6300, 8000], hz
assert code.index("then 'rumble'") < code.index("then 'dba'") < code.index("else 'rest'")
assert "p.max_dbc - p.dba_at_max_dbc > 15" in code and "greatest(p.max_dba, p.max_dbc) >= 85" in code and "p.max_dba >= 85" in code
assert "g.bands_at_max_dbc else g.bands_at_max_dba" in code or "then g.bands_at_max_dbc else g.bands_at_max_dba" in code
assert "having count(*) >= 20" in code
assert "station_id" not in code and "start_at," not in code.split("select u.grp")[1]
assert "revoke all on function public.band_shapes(int) from public" in code
assert "grant execute on function public.band_shapes(int) to anon, authenticated, service_role" in code
wi = open("/MHNP/src/whats_installed.sql").read()
assert "'oct_band_shapes.sql'" in wi and "'f:band_shapes'" in wi and wi.count("(59,") == 1
print("oct_band_shapes.sql: one read-only function, 27 frequencies in order, three groups, 20-pass floor, listed in whats_installed")
