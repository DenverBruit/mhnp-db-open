# sql/noise_daily.sql, Dec 6 2026: each day in noise_daily also keeps what full-year figures need, so a year of history
# survives even if the minute summaries and routine readings behind it are trimmed one day: the counted vehicles by kind
# (events_a, events_a_lf, events_lf), rumbles per hour, the day-night average (DNL) in dBA and dBC with its daytime and
# night parts and the minutes behind them, and the vehicles-a-day figure used for "1 in N".
# Dry-run against the live database in a transaction that was rolled back (Dec 6): 71 days in 11.5 s; DNL 68 to 71 on
# full days (Oct 27 70.3, Nov 15 68.6); the three kinds add up to events on every finished day (today can be a few short
# until the next hourly roll-up). This checks the file keeps those rules and the project's (safe to run again, listed in
# whats_installed.sql), and that the DNL formula matches the standard one.
import math, re

src = open('/MHNP/src/noise_daily.sql').read()
installed = open('/MHNP/src/whats_installed.sql').read()
code = '\n'.join(l for l in src.splitlines() if not l.lstrip().startswith('--'))

new_cols = ['events_a', 'events_a_lf', 'events_lf', 'rumbles_by_hour', 'ld_dba', 'ln_dba', 'ldn_dba',
            'lc_day', 'lc_night', 'lcdn', 'ld_minutes', 'ln_minutes', 'daily_traffic']
for c in new_cols:
    assert re.search(rf'alter table public\.noise_daily add column if not exists {c}\b', code), f'{c} added, safe to re-run'
    assert f'comment on column public.noise_daily.{c} is' in code, f'{c} explained'
    assert re.search(rf'\b{c} = excluded\.{c}\b', code), f'{c} kept up to date on refresh'

# the kinds use the same rule as events: sirens out, the same wet hours out
cls = code.split('cls as (')[1].split('),\n  cd as')[0]
assert 'l.event_class is not null and l.is_siren is not true' in cls
assert "a.slot_start >= date_trunc('hour', l.\"timestamp\")" in cls and "interval '1 hour'" in cls, 'whole hours set aside, as events'
assert "event_class = 'A')" in code and "event_class = 'A_LF')" in code and "event_class = 'LF')" in code
assert "event_class in ('A_LF', 'LF')" in code, 'rumbles = A_LF + LF'

# DNL: day 7 AM to 10 PM, night the rest, wind/rain 15-minute slots out, 10 dB night penalty, 15/9 hours
dn = code.split('dn as (')[1].split('dnd as (')[0]
assert 'between 7 and 21) as daytime' in dn
assert "nm.minute_start >= a.slot_start and nm.minute_start < a.slot_start + interval '15 minutes'" in dn
assert code.count('(15 * power(10::float8, dnd.ld / 10.0) + 9 * power(10::float8, (dnd.ln + 10) / 10.0)) / 24') == 1
assert code.count('(15 * power(10::float8, dnd.lcd / 10.0) + 9 * power(10::float8, (dnd.lcn + 10) / 10.0)) / 24') == 1
def dnl(ld, ln): return 10 * math.log10((15 * 10 ** (ld / 10) + 9 * 10 ** ((ln + 10) / 10)) / 24)
assert abs(dnl(65, 55) - 65.0) < 0.05 and abs(dnl(67.5, 62.9) - 70.3) < 0.05, 'the standard formula (Oct 27: 67.5 day, 62.9 night, 70.3)'

assert "(select s.daily_traffic from stations s where s.id = k.station_id) as daily_traffic" in code
assert 'select public.refresh_noise_daily(400);' in code, 'fills every day once'
assert "cron.schedule('noise-daily', '27 * * * *', 'select public.refresh_noise_daily(5)')" in code, 'the hourly job rebuilds 5 days (weather figures get revised later)'
assert "'select public.refresh_noise_daily(5)'" in open('/MHNP/src/scheduled_jobs.sql').read(), 'the same in scheduled_jobs.sql'
assert 'revoke execute on function public.refresh_noise_daily(integer) from public, anon, authenticated' in code
assert "'c:noise_daily.ldn_dba'" in installed and "'w:refresh_noise_daily/ldn_dba'" in installed, 'listed in whats_installed.sql'
print('ok')
