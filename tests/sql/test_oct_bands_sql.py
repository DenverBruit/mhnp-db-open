"""sql/oct_bands.sql, checked as text (the real-Postgres run is test_oct_bands_pg.mjs): the two new columns, the pass upload keeps
every column the dBZ version stored and adds the bands, same grants, and whats_installed knows the file. Also that the Pi sends
exactly the key names the database reads."""
import re
sql = open("/MHNP/src/oct_bands.sql").read()
for col in ("bands_at_max_dba", "bands_at_max_dbc"):
    assert re.search(rf"alter table public\.noise_passes add column if not exists {col} jsonb;", sql), col
def insert_cols(src, fn):
    body = src[src.index(f"create or replace function public.{fn}"):]
    m = re.search(r"insert into public\.\w+ as \w+ \(([^)]*)\)", body)
    return {c.strip() for c in m.group(1).split(",")}
dz = open("/MHNP/src/dbz.sql").read()
assert insert_cols(dz, "device_push_passes") | {"bands_at_max_dba", "bands_at_max_dbc"} == insert_cols(sql, "device_push_passes")
assert "revoke all on function public.device_push_passes(text, jsonb) from public" in sql
assert "grant execute on function public.device_push_passes(text, jsonb) to anon, authenticated, service_role" in sql
assert "revoke all on function public._clean_bands(jsonb) from public, anon, authenticated" in sql
# the recordset reads the same keys the Pi writes into the pass row
main = open("/MHNP/src/main.py").read()
for key in ("bands_at_max_dba", "bands_at_max_dbc"):
    assert f'row["{key}"]' in main and f"{key} jsonb" in sql, key
wi = open("/MHNP/src/whats_installed.sql").read()
assert "'oct_bands.sql'" in wi and "w:device_push_passes/bands_at_max_dbc" in wi
print("oct_bands.sql: new columns, upload keeps every earlier column, same grants, Pi and database use the same keys, listed in whats_installed")
