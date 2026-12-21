"""sql/pass_sound_score.sql, checked as text: one public read-only view over the pass series (no new table, function or job), the same
bands and cutoffs as the draft v0 flag (bass = 50-160 Hz minus 500 Hz-2 kHz, tone = 50-250 Hz peak over its neighbours, seconds within
10 dB of the loudest by C-weighted level, flag at bass 9 or tone 14), C-weights for all 27 bands, and listed in whats_installed."""
import re
sql = open("/MHNP/src/pass_sound_score.sql").read()
code = "\n".join(l for l in sql.splitlines() if not l.lstrip().startswith("--"))
assert "create or replace view public.noise_pass_sound_score" in code and "security_invoker = true" in code
assert "create table" not in code and "create function" not in code and "create or replace function" not in code and "cron" not in code, "no new layers"
assert "from public.noise_pass_series_bands" in code
assert "revoke all on public.noise_pass_sound_score from public, anon, authenticated" in code
assert "grant select on public.noise_pass_sound_score to anon, authenticated" in code
w = [float(x) for x in re.findall(r"\(\s*\d+,\s*(-?[\d.]+)\)", code[code.index("with cw"):code.index("sec as")])]
assert w == [-6.2, -4.4, -3.0, -2.0, -1.3, -0.8, -0.5, -0.3, -0.2, -0.1] + [0.0] * 10 + [-0.2, -0.3, -0.5, -0.8, -1.3, -2.0, -3.0], w
assert "filter (where x.band between 5 and 10)" in code, "bass: bands 50-160 Hz (band numbers 5 to 10)"
assert "filter (where x.band between 15 and 21)" in code, "mid: bands 500 Hz - 2 kHz (15 to 21)"
assert "a.band between 5 and 12" in code, "tone: bands 50-250 Hz"
assert "rel_db >= -10" in code and "max(bass_db) >= 9 or max(tone_db) >= 14" in code
for col in ("seconds_used", "bass_score", "tone_score", "best_t_s", "flag_v0"):
    assert f" as {col}" in code, col
assert "NOT a finding" in sql and "continuum" in sql
wi = open("/MHNP/src/whats_installed.sql").read()
assert "'pass_sound_score.sql'" in wi and "v:noise_pass_sound_score" in wi and wi.count("(63,") == 1
print("pass_sound_score.sql: one public read-only view over the series, v0 bands and cutoffs, no new layer, listed in whats_installed")
