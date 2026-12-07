"""research_set_asides.sql: structure checks (no database needed).

Sirens and wind/rain are left out of the research averages (research_hourly, research_daily) and of burst_facts, all through
one function, research_set_aside_minutes(). The behaviour was checked against the live database on Nov 19 2026 (meter-01,
30 days: 239 siren minutes, 1,680 weather minutes set aside).
"""
import re

asides = open("/MHNP/src/research_set_asides.sql").read()
burst = open("/MHNP/src/burst_facts.sql").read()
research = open("/MHNP/src/research_data.sql").read()
installed = open("/MHNP/src/whats_installed.sql").read()


def body(sql, name):
    m = re.search(r"function public\." + name + r"\(.*?\$\$(.*?)\$\$", sql, re.S)
    assert m, f"no {name} in file"
    return m.group(1)


aside = body(asides, "research_set_aside_minutes")
for must in ("l.is_siren", "public.noise_passes", "interval '10 seconds'", "interval '15 seconds'",
             "public.weather_aside", "public.weather_slot_of(nm.minute_start)", "generate_series"):
    assert must in aside, f"research_set_aside_minutes lost: {must}"

for name in ("research_hourly", "research_daily"):
    b = body(asides, name)
    assert "research_set_aside_minutes" in b, f"{name} doesn't use the set-asides"
    assert "reason is null" in b, f"{name} doesn't keep only the kept minutes"
    assert "siren_minutes" in b and "weather_minutes" in b, f"{name} lost the set-aside counts"
    # the return type changed, so each must be dropped before it is made (also in research_data.sql, so a re-run works)
    assert re.search(r"drop function if exists public\." + name, asides), f"{name} not dropped first"
    assert re.search(r"drop function if exists public\." + name, research), f"research_data.sql can't be re-run ({name})"
    assert re.search(r"grant execute on function public\." + name, asides), f"{name} lost its grant"

# Lden keeps its definition
assert "(le + 5) / 10" in asides and "(ln + 10) / 10" in asides

assert "research_set_aside_minutes" in body(burst, "burst_facts") and "a.reason = 'siren'" in burst, \
    "burst_facts no longer leaves out sirens (its numbers must match the chart, which uses research_hourly)"

assert re.search(r"'research_set_asides\.sql',\s*array\['f:research_set_aside_minutes'", installed), \
    "whats_installed.sql does not list research_set_asides.sql"
print("research_set_asides.sql: sirens + weather left out of hourly/daily/burst figures; whats_installed lists it")
