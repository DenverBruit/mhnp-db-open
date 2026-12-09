"""sql/oct_band_series.sql, checked as text (the real-Postgres run is test_oct_band_series_pg.mjs): a public read-only table and view, the
pass upload keeps every column oct_bands.sql stored and adds only the series, same grants, the Pi sends the key the database
reads, and whats_installed knows the file."""
import re
sql = open("/MHNP/src/oct_band_series.sql").read()
code = "\n".join(l for l in sql.splitlines() if not l.lstrip().startswith("--"))
assert "create table if not exists public.noise_pass_series" in code and "on delete cascade" in code
assert "alter table public.noise_pass_series enable row level security" in code
assert "revoke all on public.noise_pass_series from public, anon, authenticated" in code
assert "revoke all on public.noise_pass_series_bands from public, anon, authenticated" in code and "security_invoker = true" in code
assert "select public.grant_api_access('public.noise_pass_series', '{select}')" in code, 'read-only grant through grant_api_access'
assert code.count('create policy') == 1 and 'for select to anon, authenticated using (true)' in code, 'one select policy and no write policy'
assert 'grant select on public.noise_pass_series_bands to anon, authenticated' in code
assert 'PUBLIC' in sql and 'PRIVATE' not in sql
def insert_cols(src, fn):
    body = src[src.index(f"create or replace function public.{fn}"):]
    return {c.strip() for c in re.search(r"insert into public\.\w+ as \w+ \(([^)]*)\)", body).group(1).split(",")}
assert insert_cols(open("/MHNP/src/oct_bands.sql").read(), "device_push_passes") == insert_cols(sql, "device_push_passes")
assert "revoke all on function public.device_push_passes(text, jsonb) from public" in code
assert "grant execute on function public.device_push_passes(text, jsonb) to anon, authenticated, service_role" in code
assert "revoke all on function public._clean_series(jsonb) from public, anon, authenticated" in code
body = code[code.index("with freq"):code.index("select s.station_id")]
hz = [float(x) for x in re.findall(r"\(\s*\d+,\s*([\d.]+)\)", body)]
assert hz == [20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500, 630, 800, 1000, 1250, 1600, 2000, 2500,
              3150, 4000, 5000, 6300, 8000], hz
assert '"bands_series"' in open("/MHNP/src/main.py").read() and "bands_series jsonb" in code
wi = open("/MHNP/src/whats_installed.sql").read()
assert "'oct_band_series.sql'" in wi and "w:device_push_passes/_clean_series" in wi and wi.count("(57,") == 1
print("oct_band_series.sql: public read-only table and view, upload keeps every earlier column, Pi and database use the same key, listed in whats_installed")
