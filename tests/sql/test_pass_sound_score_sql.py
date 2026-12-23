"""sql/pass_sound_score.sql, checked as text: one read-only function over the pass series, taking a station and a time window (no new table, cache or job), the same
bands and cutoffs as the draft v0 flag (bass = 50-160 Hz minus 500 Hz-2 kHz, tone = 50-250 Hz peak over its neighbours, seconds within
10 dB of the loudest by C-weighted level, flag at bass 9 or tone 14), C-weights for all 27 bands, and listed in whats_installed."""
import re
sql = open("/MHNP/src/pass_sound_score.sql").read()
code = "\n".join(l for l in sql.splitlines() if not l.lstrip().startswith("--"))
assert "create or replace function public.pass_sound_score(p_station text, p_from timestamptz, p_to timestamptz)" in code and "language sql stable" in code
assert "create table" not in code and "create view" not in code and "cron" not in code and code.count("create or replace function") == 1, "no new layers"
assert "drop view if exists public.noise_pass_sound_score" in code, "the first (too slow) view version is removed"
assert "from public.noise_pass_series_bands" in code and "start_at >= p_from and noise_pass_series_bands.start_at < p_to" in code, "the window is applied first"
assert "revoke all on function public.pass_sound_score(text, timestamptz, timestamptz) from public, anon, authenticated" in code
assert "grant execute on function public.pass_sound_score(text, timestamptz, timestamptz) to anon, authenticated, service_role" in code
w = [float(x) for x in re.findall(r"\(\s*\d+,\s*(-?[\d.]+)\)", code[code.index("with cw"):code.index("sec as")])]
assert w == [-6.2, -4.4, -3.0, -2.0, -1.3, -0.8, -0.5, -0.3, -0.2, -0.1] + [0.0] * 10 + [-0.2, -0.3, -0.5, -0.8, -1.3, -2.0, -3.0], w
assert "filter (where x.band between 5 and 10)" in code, "bass: bands 50-160 Hz (band numbers 5 to 10)"
assert "filter (where x.band between 15 and 21)" in code, "mid: bands 500 Hz - 2 kHz (15 to 21)"
assert "a.band between 5 and 12" in code, "tone: bands 50-250 Hz"
assert "rel_db >= -10" in code and "max(sc.bass_db) >= 9 or max(sc.tone_db) >= 14" in code
assert "returns table (station_id text, start_at timestamptz, seconds_used int, bass_score numeric, tone_score numeric, best_t_s int, flag_v0 boolean)" in code
assert "NOT a finding" in sql and "continuum" in sql
wi = open("/MHNP/src/whats_installed.sql").read()
assert "'pass_sound_score.sql'" in wi and "f:pass_sound_score" in wi and wi.count("(63,") == 1
print("pass_sound_score.sql: one read-only function over the series, v0 bands and cutoffs, no new layer, listed in whats_installed")
