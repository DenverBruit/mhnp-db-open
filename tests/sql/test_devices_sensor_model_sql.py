"""sql/devices_sensor_model.sql, checked as text (the real-Postgres run was done by hand against PGlite): the two columns, device_seen
keeps every field devices_sensor_status.sql stored and adds only sensor_model and bands_mode, same grants, the Pi sends the keys the
database reads, and whats_installed knows the file."""
import re
sql = open("/MHNP/src/devices_sensor_model.sql").read()
prev = open("/MHNP/src/devices_sensor_status.sql").read()
for col in ("sensor_model", "bands_mode"):
    assert f"alter table public.devices add column if not exists {col} text;" in sql, col
def set_cols(src):
    body = src[src.index("create or replace function public.device_seen"):]
    return set(re.findall(r"^\s+(\w+)\s+= ", body, re.M))
assert set_cols(prev) | {"sensor_model", "bands_mode"} == set_cols(sql), set_cols(sql) ^ set_cols(prev)
for col in ("sensor_model", "bands_mode"):
    assert re.search(rf"{col}\s*=\s*case when p_health \? '{col}' then ", sql), col
assert "revoke all on function public.device_seen(text, jsonb) from public" in sql
assert "grant execute on function public.device_seen(text, jsonb) to anon, authenticated, service_role" in sql
main = open("/MHNP/src/main.py").read()
for key in ("sensor_model", "bands_mode"):
    assert f'"{key}":' in main, key
wi = open("/MHNP/src/whats_installed.sql").read()
assert "'devices_sensor_model.sql'" in wi and "w:device_seen/bands_mode" in wi and wi.count("(58,") == 1
print("devices_sensor_model.sql: two columns, device_seen keeps every earlier field, same grants, Pi and database use the same keys, listed in whats_installed")
