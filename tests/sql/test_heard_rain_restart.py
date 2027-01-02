# heard_rain_restart.sql: meter-01's "usual background" for heard rain starts again with the new hardware on Jan 1 2027.
# The function must be the same in weather_15min.sql, so running either file leaves the same rule.
import re
read = lambda f: open('/MHNP/src/' + f).read()
pat = r"create or replace function public\.weather_acoustic_fill.*?\$fn\$;"
a = re.search(pat, read('weather_15min.sql'), re.S).group(0)
new = read('heard_rain_restart.sql')
assert re.search(pat, new, re.S).group(0) == a, 'the two copies of weather_acoustic_fill differ'
assert "t.slot_start < '2027-01-01 07:00+00'::timestamptz" in a and "d.slot_start >= '2027-01-01 07:00+00'::timestamptz" in a
assert new.index('select public.weather_acoustic_fill(') < new.index('select public.weather_aside_refresh(')
print('heard rain restart: same function in both files, meter-01 compares only with new-hardware readings from Jan 1 OK')
