# sql/burst_cache.sql (Nov 22 2026): the bursts chart's numbers worked out once an hour into two small tables.
# The file was dry-run against the live database inside a transaction that was then rolled back (361 hours for meter-01,
# night and day facts, the job made, the public key able to read both tables, 4.4 s). This checks the file keeps the
# project's rules: RLS on before grant_api_access, a read policy, everything safe to run again, the job scheduled only if
# missing, the refresh kept away from the public key, and the file listed in whats_installed.sql.
# Later on Nov 22: a third table, burst_night_cache, holds one typical night (10 PM to 7 AM) of the last 14 complete ones
# in 5-minute bins with dBA and dBC (the middle number of extremely loud vehicles; complete nights with nothing set aside
# for weather). It replaced burst_night_hour_cache (one 2 AM hour, too few vehicles to tell from ordinary traffic), which
# the file drops. Applied live: it picked Fri Nov 20 (35 vehicles; every one of the 14 nights had at least 23).
# Nov 23 2026: weekday/weekend applied live: weeknight Sun Nov 15 (35, of 9 weeknights), weekend Sat Nov 21 (37, of 4).
import re

src = open('/MHNP/src/burst_cache.sql').read()
installed = open('/MHNP/src/whats_installed.sql').read()
code = '\n'.join(l for l in src.splitlines() if not l.lstrip().startswith('--'))

for t in ('burst_hourly_cache', 'burst_facts_cache', 'burst_night_cache'):
    assert f'create table if not exists public.{t}' in code, t
    rls = code.index(f'alter table public.{t} enable row level security')
    grant = code.index(f"select public.grant_api_access('public.{t}', '{{select}}')")
    assert rls < grant, f'{t}: RLS before the grant'
    assert f'drop policy if exists' in code and re.search(rf'create policy "[^"]+" on public\.{t} for select to anon, authenticated using \(true\)', code), t

assert 'create or replace function public.burst_cache_refresh' in code
assert 'revoke all on function public.burst_cache_refresh(int) from public, anon, authenticated' in code, 'the public key cannot run the refresh'
assert re.search(r"cron\.schedule\('burst-cache', '17 \* \* \* \*', 'select public\.burst_cache_refresh\(\)'\)\s*where not exists \(select 1 from cron\.job where jobname = 'burst-cache'\)", code), 'scheduled only if missing'
assert code.strip().endswith('select public.burst_cache_refresh();'), 'fills the tables at the end'
for f in ('research_hourly(st, t_from, t_to)', "burst_facts(st, t_to - interval '14 days', t_to, 'America/Denver')"):
    assert f in code, f
assert re.search(r"\(46, 'burst_cache\.sql',\s*array\['t:burst_hourly_cache','t:burst_facts_cache','f:burst_cache_refresh','t:burst_night_cache','c:burst_hourly_cache\.lamax','c:burst_night_cache\.kind'\]\)", installed), 'listed as #46'
for c in ('minutes', 'lamax', 'siren_minutes', 'weather_minutes'):
    assert f'alter table public.burst_hourly_cache add column if not exists {c} ' in code, c
assert "extract(hour from c.hour_start at time zone 'America/Denver') >= 22 or extract(hour from c.hour_start at time zone 'America/Denver') < 7" in code, '10 PM to 7 AM'
assert 'having count(*) = 9 and sum(coalesce(h.minutes, 0)) >= 513 and sum(coalesce(h.weather_minutes, 0)) = 0' in code, 'complete nights, no weather'
assert "l.is_siren is not true" in code.split('insert into public.burst_night_cache')[1], 'no sirens'
assert 'order by cnt.loud, cnt.t0' in code and 'cand.rk = cand.nn / 2 + 1' in code, 'the middle by loud vehicles'
assert '/ 300)::int' in code, '5-minute bins'
assert "l.event_class in ('LF', 'A_LF')" in code, 'rumbles counted'
assert 'max(m.lcmax)' in code, 'dBC kept'
assert 'filter (where not mm.counted and mm.lamax >= 60)' in code, 'rumble gap against ordinary vehicles, minute by minute'
assert 'drop table if exists public.burst_night_hour_cache;' in code, 'the 2 AM table dropped'
assert 'add column if not exists sirens int' in code and 'l.is_siren is true' in code, 'sirens marked per bin'
assert 'count(*) filter (where coalesce(l.peak_dba, l.dba) >= 60) as n60' in code, "the night's vehicles at 60 dBA or more"
assert 'delete from public.burst_night_cache c where c.computed_at < t_to' in code, 'old rows cleared'
# Nov 23 2026: a typical weeknight and a typical weekend night (Friday and Saturday nights), each picked the same way
assert "add column if not exists kind text not null default 'weekday'" in code, 'kind column'
assert 'add primary key (station_id, kind, bin_start)' in code and 'drop constraint if exists burst_night_cache_pkey' in code, 'key includes kind, safe to run again'
assert "foreach kd in array array['weekday', 'weekend'] loop" in code, 'both kinds'
assert "(extract(isodow from h.night) in (5, 6)) = (kd = 'weekend')" in code, 'Friday and Saturday nights are the weekend'
assert 'select st, kd, p.t0' in code, 'kind stored'
print('burst cache SQL: tables, RLS before grants, read policies, idempotent job, private refresh, listed as #46 OK')
