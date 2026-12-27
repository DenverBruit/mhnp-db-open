"""sql/oct_band_shapes.sql, checked as text: one read-only function and nothing stored, 27 centre frequencies in order, the three
groups and their order, the 20-pass floor, the start date (membrane fix) and the wind/rain set-aside, the first and last day in the
answer, granted to the API roles, and whats_installed knows the file."""
import re
sql = open("/MHNP/src/oct_band_shapes.sql").read()
code = "\n".join(l for l in sql.splitlines() if not l.lstrip().startswith("--"))
low = code.lower()
assert "drop function if exists public.band_shapes(int);" in code
assert "create or replace function public.band_shapes(p_days int default 90, p_since timestamptz default '2026-12-18 07:00:00+00', p_groups text[] default null)" in code and "stable" in low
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
final = code.split("select u.grp")[1]
assert "station_id" not in final and "start_at" not in final        # no station and no single pass time in the answer
assert "first_day date, last_day date" in code and "at time zone 'America/Denver'" in code
assert "coalesce(p_since" in code and "greatest(now() - make_interval" in code     # window = the later of p_days and p_since
assert "not exists (select 1 from public.weather_aside w" in code and "w.slot_start = to_timestamp(floor(extract(epoch from x.start_at) / 900) * 900)" in code   # same wind/rain slot as every count on the site (written out: in_weather_set_aside() per pass was too slow for the API's 3 s limit)
assert "not public.in_weather_set_aside" not in code
assert "revoke all on function public.band_shapes(int, timestamptz, text[]) from public" in code
assert "grant execute on function public.band_shapes(int, timestamptz, text[]) to anon, authenticated, service_role" in code
wi = open("/MHNP/src/whats_installed.sql").read()
assert "'oct_band_shapes.sql'" in wi and "'f:band_shapes'" in wi and wi.count("(59,") == 1
print("oct_band_shapes.sql: one read-only function, 27 frequencies in order, three groups, 20-pass floor, start date, weather set-aside, first/last day, listed in whats_installed")
