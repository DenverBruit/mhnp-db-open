# sql/monthly_stats.sql, Dec 8 2026: monthly_stats also keeps night_ge70, the month's night events (10 PM to 7 AM) of at least
# 70 dBA, counted by the same rule as `night` (sirens out, wet hours out, only days with half uptime). The Noise at Night WHO
# fold reads it: with windows closed (about 25 dB cut) a vehicle needs about 70 dBA outside to top the WHO's 45 dB inside.
# The file stays safe to run again, and the column is listed in whats_installed.sql.
import re

src = open('/MHNP/src/monthly_stats.sql').read()
installed = open('/MHNP/src/whats_installed.sql').read()
code = '\n'.join(l for l in src.splitlines() if not l.lstrip().startswith('--'))

assert re.search(r'night_ge70\s+integer not null default 0', code.split('alter table')[0]), 'in the table definition'
assert 'alter table public.monthly_stats add column if not exists night_ge70 integer not null default 0;' in code, 'added to an older table'
tot = code.split('tot as (')[1].split('nl as (')[0]
night = "(extract(hour from t) >= 22 or extract(hour from t) < 7)"
assert f"(count(*) filter (where {night} and dba >= 70))::int as night_ge70" in tot, 'same night window as night, 70 dBA or more'
assert 'from kept group by 1' in tot, 'counted from the kept events (sirens, wet hours and thin days out)'
assert 'night, night_ge70, nights_loud' in code and 'coalesce(tot.night_ge70, 0)' in code, 'written on refresh'
assert 'night_ge70 = excluded.night_ge70' in code, 'kept up to date on re-run'
assert "'c:monthly_stats.night_ge70'" in installed, 'listed in whats_installed.sql'
print('monthly_stats night_ge70 OK')
