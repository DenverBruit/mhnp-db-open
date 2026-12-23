# Our own speaker tests are set aside like bad weather: both copies of weather_slot_reason() must ask meter_test_slot() FIRST
# (rerunning either file must not bring the tests back into the counts), and the listed times must make sense.
import re, datetime as dt
SRC = "/MHNP/src/"
for name in ("weather_15min.sql", "bench_weather.sql"):
    s = open(SRC + name).read(); body = s[s.index("function public.weather_slot_reason("):]; body = body[:body.index("end\n$$;")]
    first = body.index("when "); assert body[first:].startswith("when public.meter_test_slot(p_station, p_slot) then 'meter test'"), name
s = open(SRC + "meter_test_times.sql").read()
rows = re.findall(r"\('([\w-]+)',\s+timestamptz '([^']+)', timestamptz '([^']+)'\)", s); assert len(rows) >= 5, rows
P = lambda x: dt.datetime.fromisoformat(x + ":00")
for st, a, b in rows:
    a, b = P(a), P(b)
    assert a < b <= a + dt.timedelta(hours=6), ("a test lasts minutes, not days", st, a, b)
    assert a.minute % 15 == 0 and b.minute % 15 == 0 and a.second == b.second == 0, ("whole 15-minute slots", st, a, b)
def hit(st, slot): return any(st == r[0] and slot < P(r[2]) and slot + dt.timedelta(minutes=15) > P(r[1]) for r in rows)
T = lambda x: dt.datetime.fromisoformat(x + "-07:00")
assert hit("meter-01", T("2026-12-17 22:45:00")) and hit("meter-01", T("2026-12-19 20:15:00")) and not hit("bench-zero", T("2026-12-19 20:15:00"))
assert not hit("meter-01", T("2026-12-17 23:00:00")) and not hit("meter-01", T("2026-12-17 22:15:00")) and not hit("meter-01", T("2026-12-18 22:45:00"))
assert "p_slot < t.t_to and p_slot + interval '15 minutes' > t.t_from" in s, "the rule tested here is the one in the file"
print("METER TEST TIMES OK")
