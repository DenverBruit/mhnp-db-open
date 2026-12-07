"""Sound labels are not stored or public (sql/label_privacy.sql, Dec 2 2026), and no older SQL file undoes that."""
import re, glob

def read(name):
    return open("/MHNP/src/" + name).read()

# every copy of device_push_reading leaves the labels blank, so re-running an older file can't start storing them again
for name in ["device_auth.sql", "event_baseline.sql", "research_data.sql", "label_privacy.sql"]:
    s = read(name)
    body = s[s.index("function public.device_push_reading("):]
    body = body[:body.index("$fn$;")]
    assert "p_row->>'audio_group'" not in body and "p_row->'audio_labels'" not in body, name + " still stores labels"
    assert re.search(r"null, null", body), name

new = read("label_privacy.sql")
for col in ["base_dba", "base_dbc", "duration_s", "lae", "lce"]:
    assert f"p_row->>'{col}'" in new, "label_privacy.sql must keep saving " + col

# the public column list: everything the site reads, and no label column
cols = re.search(r"grant select \((.*?)\) on public\.noise_logs to anon, authenticated;", new, re.S).group(1)
cols = {c.strip().strip('"') for c in cols.split(",")}
assert cols == {"id", "timestamp", "dba", "dbc", "peak_dba", "station_id", "is_siren", "is_exceedance", "siren_detected",
                "delta", "event_class", "base_dba", "base_dbc", "duration_s", "lae", "lce"}, cols
assert "revoke select on public.noise_logs from anon, authenticated;" in new

# the research view keeps its column, always blank
for name in ["passes.sql", "label_privacy.sql"]:
    s = read(name)
    assert "null::text as audio_group" in s and "l.audio_group" not in s, name

# nothing hands the label-reading function back to the public
for name in ["speedup.sql", "weather_counts.sql", "label_privacy.sql"]:
    s = read(name)
    assert not re.search(r"grant execute on function public\.audio_group_counts", s), name
    assert "revoke execute on function public.audio_group_counts(text, integer) from public, anon, authenticated;" in s, name

assert "'label_privacy.sql'" in read("whats_installed.sql")
print("sound labels: not stored, not public, older files agree")
