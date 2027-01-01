"""sql/device_history.sql, checked as text (the real-Postgres run is test_device_history_pg.mjs): device_seen keeps every field
devices_sensor_model.sql stored and adds only code_version, the new table is private, and whats_installed knows the file."""
import re
sql = open("/MHNP/src/device_history.sql").read()
prev = open("/MHNP/src/devices_sensor_model.sql").read()
def set_cols(src):
    body = src[src.index("create or replace function public.device_seen"):]
    return set(re.findall(r"^\s+(\w+)\s+= ", body, re.M))
assert set_cols(prev) | {"code_version"} == set_cols(sql), set_cols(sql) ^ set_cols(prev)
assert "alter table public.device_history enable row level security;" in sql
assert "select public.grant_api_access('public.device_history');" in sql
assert "grant execute on function public.device_seen(text, jsonb) to anon, authenticated, service_role" in sql
wi = open("/MHNP/src/whats_installed.sql").read()
assert "'device_history.sql'" in wi and "w:device_seen/code_version" in wi and wi.count("(65,") == 1
print("device_history.sql: device_seen keeps every earlier field, table is private, listed in whats_installed")
