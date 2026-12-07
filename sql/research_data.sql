-- RESEARCH DATA: research-grade averages alongside the event counts.
--
-- WHY: the routine readings (one every 15 s, the loudest quarter-second of one second) are snapshots: 14 of every 15 seconds
-- are never recorded, so a true Leq can't be rebuilt from them. Researchers report energy averages (Leq), percentiles (L10,
-- L50, L90), night and 24-hour levels (Lnight, Lden) and, for intermittent noise, the Intermittency Ratio. With the updated
-- main.py, each monitor now summarizes EVERY quarter-second reading once a minute and uploads the minutes in batches.
--
-- WHAT IT ADDS (nothing existing changes; the event counts and the site's numbers stay as they are):
--   noise_minute             one row per monitor per minute: n (readings, about 240), LAeq/LCeq, LAmax/LCmax, L10/L50/L90 for
--                            both scales, seconds meeting the "very loud" and rumble rules, and 1-dB histograms of the readings.
--                            Public, like noise_hourly. About 0.8 MB per monitor per day (the histograms are half of it).
--   device_push_minutes()    how a Pi uploads a batch of minutes (its device token decides the station, as for events).
--   noise_logs columns       duration_s (event length), lae / lce (the event's sound exposure level: its total sound energy,
--                            dB re 1 s). device_push_reading() is replaced to store them (it also keeps base_dba/base_dbc).
--   research_hourly()        per hour: true LAeq/LCeq, maxima, exact L10/L50/L90 (from the merged histograms), coverage, and the
--                            Intermittency Ratio (IR, % of the hour's sound energy from distinct events; Wunderli et al. 2016,
--                            the measure used by the Swiss study the site cites).
--   research_daily()         per day: Lday (7 am-7 pm), Levening (7-10 pm), Lnight (Denver's quiet hours, 10 pm-7 am) and Lden,
--                            in Denver time, with the coverage of each period.
--
-- NOTE (Nov 19 2026): research_set_asides.sql replaces research_hourly() and research_daily() (they now leave out sirens and
-- wind/rain). If you re-run this file, run research_set_asides.sql and then burst_facts.sql again afterwards.
--
-- ORDER DOESN'T MATTER: until this file runs, the Pi keeps its minutes locally and retries hourly; the event fields are ignored.
-- Needs device_auth.sql and event_baseline.sql. Safe to run more than once. Paste the whole file and press Run.

-- ===== Events: length and sound exposure =====================================================================================
alter table public.noise_logs add column if not exists duration_s real;
alter table public.noise_logs add column if not exists lae real;
alter table public.noise_logs add column if not exists lce real;
comment on column public.noise_logs.duration_s is 'Events only: how long the event lasted, seconds.';
comment on column public.noise_logs.lae is 'Events only: sound exposure level of the event, dBA re 1 s (its total A-weighted sound energy).';
comment on column public.noise_logs.lce is 'Events only: sound exposure level of the event, dBC re 1 s.';
grant select (duration_s, lae, lce) on public.noise_logs to anon, authenticated;

-- Same as event_baseline.sql's version, plus duration_s / lae / lce (events only; a bad value is dropped, never a reason to refuse).
-- Sound labels are not stored (label_privacy.sql, Dec 2 2026): audio_group and audio_labels are always blank.
create or replace function public.device_push_reading(p_token text, p_row jsonb)
returns boolean
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  d   public.devices := public._device_from_token(p_token);
  ts  timestamptz;
  a   real;
  c   real;
  ba  real;
  bc  real;
  du  real;
  ea  real;
  ec  real;
  n   integer;
  is_event boolean := nullif(p_row->>'event_class', '') is not null;
begin
  if d.station_id is null then
    raise exception 'device % has no station assigned', d.hardware_serial;    -- the API answers 400; the Pi keeps the event
  end if;
  ts := (p_row->>'timestamp')::timestamptz;
  a  := (p_row->>'dba')::real;
  c  := (p_row->>'dbc')::real;
  if ts is null or a is null or c is null then
    raise exception 'timestamp, dba and dbc are required';
  end if;
  if ts > now() + interval '10 minutes' then
    raise exception 'timestamp % is in the future', ts;
  end if;
  if a < 0 or a > 160 or c < 0 or c > 160 then
    raise exception 'level out of range (dBA %, dBC %)', a, c;
  end if;
  -- optional event details: the pre-event baseline, the length and the sound exposure
  begin ba := (p_row->>'base_dba')::real; bc := (p_row->>'base_dbc')::real; exception when others then ba := null; bc := null; end;
  if not is_event or ba is null or bc is null or ba < 0 or ba > 160 or bc < 0 or bc > 160 then ba := null; bc := null; end if;
  begin du := (p_row->>'duration_s')::real; exception when others then du := null; end;
  if not is_event or du < 0 or du > 3600 then du := null; end if;
  begin ea := (p_row->>'lae')::real; ec := (p_row->>'lce')::real; exception when others then ea := null; ec := null; end;
  if not is_event or ea is null or ec is null or ea < 0 or ea > 200 or ec < 0 or ec > 200 then ea := null; ec := null; end if;

  insert into public.noise_logs (station_id, "timestamp", dba, dbc, is_siren, event_class, audio_group, audio_labels,
                                 base_dba, base_dbc, duration_s, lae, lce)
  values (d.station_id, ts, a, c,
          coalesce((p_row->>'is_siren')::boolean, false),
          nullif(left(p_row->>'event_class', 16), ''),
          null, null,   -- no sound labels are stored (label_privacy.sql)
          ba, bc, du, ea, ec)
  on conflict do nothing;                                                     -- a copy of a stored reading (device_auth.sql PART 2's index)
  get diagnostics n = row_count;
  return n > 0;
end
$fn$;
revoke all on function public.device_push_reading(text, jsonb) from public;
grant execute on function public.device_push_reading(text, jsonb) to anon, authenticated, service_role;

-- ===== Minute summaries ======================================================================================================
create table if not exists public.noise_minute (
  station_id   text        not null,
  minute_start timestamptz not null,          -- start of the UTC minute
  n            smallint    not null,          -- quarter-second readings in the minute (about 240 when nothing was missed)
  seconds      smallint,                      -- one-second windows in the minute
  laeq real, lceq real,                       -- energy averages of every reading
  lamax real, lcmax real,                     -- loudest quarter-second
  la10 real, la50 real, la90 real,            -- levels exceeded 10 / 50 / 90 % of the minute (L90 = background)
  lc10 real, lc50 real, lc90 real,
  sec_a        smallint,                      -- seconds at or over 85 dBA (event classes A / A_LF)
  sec_lf       smallint,                      -- seconds meeting the rumble rule (LF / A_LF)
  hist_a       jsonb,                         -- {"dBA rounded to 1 dB": number of readings}
  hist_c       jsonb,
  received_at  timestamptz not null default now(),
  primary key (station_id, minute_start)
);
comment on table public.noise_minute is 'One row per monitor per minute, summarizing every quarter-second reading (main.py MINUTE_SUMMARIES). For research use: see research_hourly() and research_daily().';

alter table public.noise_minute enable row level security;
drop policy if exists "public can read minute summaries" on public.noise_minute;
create policy "public can read minute summaries" on public.noise_minute for select to anon, authenticated using (true);
revoke all on public.noise_minute from anon, authenticated;
grant select on public.noise_minute to anon, authenticated;

-- A Pi uploads up to 200 minutes at a time. Bad rows are skipped, copies of stored minutes are ignored. Returns rows stored.
create or replace function public.device_push_minutes(p_token text, p_rows jsonb)
returns integer
language plpgsql volatile security definer
set search_path = public, pg_temp
as $fn$
declare
  d public.devices := public._device_from_token(p_token);
  n integer;
begin
  if d.station_id is null then
    raise exception 'device % has no station assigned', d.hardware_serial;
  end if;
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) > 200 then
    raise exception 'p_rows must be an array of at most 200 minutes';
  end if;
  insert into public.noise_minute as m (station_id, minute_start, n, seconds, laeq, lceq, lamax, lcmax,
                                        la10, la50, la90, lc10, lc50, lc90, sec_a, sec_lf, hist_a, hist_c)
  select d.station_id, x.minute_start, x.n, x.seconds, x.laeq, x.lceq, x.lamax, x.lcmax,
         x.la10, x.la50, x.la90, x.lc10, x.lc50, x.lc90, x.sec_a, x.sec_lf, x.hist_a, x.hist_c
  from jsonb_to_recordset(p_rows) as x(minute_start timestamptz, n smallint, seconds smallint, laeq real, lceq real,
                                        lamax real, lcmax real, la10 real, la50 real, la90 real, lc10 real, lc50 real, lc90 real,
                                        sec_a smallint, sec_lf smallint, hist_a jsonb, hist_c jsonb)
  where x.minute_start is not null and x.minute_start <= now() + interval '10 minutes'
    and x.minute_start = date_trunc('minute', x.minute_start)
    and x.n between 1 and 400
    and x.laeq between 0 and 160 and x.lceq between 0 and 160
    and coalesce(x.lamax, 0) between 0 and 160 and coalesce(x.lcmax, 0) between 0 and 160
    and (x.hist_a is null or jsonb_typeof(x.hist_a) = 'object') and (x.hist_c is null or jsonb_typeof(x.hist_c) = 'object')
  on conflict (station_id, minute_start) do nothing;
  get diagnostics n = row_count;
  return n;
end
$fn$;
revoke all on function public.device_push_minutes(text, jsonb) from public;
grant execute on function public.device_push_minutes(text, jsonb) to anon, authenticated, service_role;

-- ===== Hourly research summary ===============================================================================================
-- coverage = readings received / readings expected (240 a minute). Percentiles come from the merged 1-dB histograms, so they
-- are exact to the dB. IR (Intermittency Ratio): the share of the hour's sound energy carried by readings more than 3 dB above
-- the hour's Leq (Wunderli et al. 2016, J Expo Sci Environ Epidemiol); 0 = steady sound, 100 = all energy in events.
drop function if exists public.research_hourly(text, timestamptz, timestamptz);   -- research_set_asides.sql adds columns
create or replace function public.research_hourly(p_station text, p_from timestamptz, p_to timestamptz)
returns table (
  hour_start timestamptz, minutes integer, coverage real,
  laeq real, lceq real, lamax real, lcmax real,
  la10 real, la50 real, la90 real, lc10 real, lc50 real, lc90 real,
  ir_a real, ir_c real, sec_a integer, sec_lf integer
)
language sql stable security invoker
set search_path = public
as $$
  with m as (
    select * from public.noise_minute
    where station_id = p_station and minute_start >= p_from and minute_start < p_to
  ),
  h as (
    select date_trunc('hour', minute_start) as hr, count(*)::int as minutes, sum(n)::real as n,
           10 * log(sum(n * power(10::float8, laeq / 10.0)) / sum(n)) as laeq,
           10 * log(sum(n * power(10::float8, lceq / 10.0)) / sum(n)) as lceq,
           max(lamax) as lamax, max(lcmax) as lcmax, sum(sec_a)::int as sec_a, sum(sec_lf)::int as sec_lf
    from m group by 1
  ),
  bins as (   -- merged histograms: (hour, scale, level, readings)
    select date_trunc('hour', m.minute_start) as hr, 'a' as sc, e.key::int as lvl, sum(e.value::int) as cnt
    from m, jsonb_each_text(m.hist_a) e group by 1, 2, 3
    union all
    select date_trunc('hour', m.minute_start), 'c', e.key::int, sum(e.value::int)
    from m, jsonb_each_text(m.hist_c) e group by 1, 2, 3
  ),
  cum as (
    select b.*, sum(cnt) over (partition by hr, sc order by lvl desc) as from_top, sum(cnt) over (partition by hr, sc) as total,
           cnt * power(10::float8, lvl / 10.0) as energy
    from bins b
  ),
  pct as (
    select c.hr, c.sc,
           max(lvl) filter (where from_top >= 0.10 * total) as l10,
           max(lvl) filter (where from_top >= 0.50 * total) as l50,
           max(lvl) filter (where from_top >= 0.90 * total) as l90,
           100.0 * sum(energy) filter (where lvl > (case c.sc when 'a' then h.laeq else h.lceq end) + 3) / nullif(sum(energy), 0) as ir
    from cum c join h on h.hr = c.hr
    group by 1, 2
  )
  select h.hr, h.minutes, round((h.n / (60 * 240.0))::numeric, 3)::real,
         round(h.laeq::numeric, 1)::real, round(h.lceq::numeric, 1)::real, h.lamax, h.lcmax,
         pa.l10::real, pa.l50::real, pa.l90::real, pc.l10::real, pc.l50::real, pc.l90::real,
         round(coalesce(pa.ir, 0)::numeric, 1)::real, round(coalesce(pc.ir, 0)::numeric, 1)::real, h.sec_a, h.sec_lf
  from h
  left join pct pa on pa.hr = h.hr and pa.sc = 'a'
  left join pct pc on pc.hr = h.hr and pc.sc = 'c'
  order by h.hr;
$$;
grant execute on function public.research_hourly(text, timestamptz, timestamptz) to anon, authenticated;

-- ===== Daily research summary (Denver time) ==================================================================================
-- A "day" runs 7 am to 7 am, so each night is credited to the evening it starts. Lden = 10 log10 of
-- (12 h x 10^(Lday/10) + 3 h x 10^((Levening+5)/10) + 9 h x 10^((Lnight+10)/10)) / 24, with the evening and night penalties of
-- the usual definition and Denver's quiet hours (10 pm-7 am) as the night. Coverage = share of expected readings received.
drop function if exists public.research_daily(text, date, date);   -- research_set_asides.sql adds columns
create or replace function public.research_daily(p_station text, p_from date, p_to date)
returns table (
  day date, lday real, levening real, lnight real, lden real,
  coverage_day real, coverage_evening real, coverage_night real,
  lnight_c real, sec_a integer, sec_lf integer
)
language sql stable security invoker
set search_path = public
as $$
  with m as (
    select nm.*, nm.minute_start at time zone 'America/Denver' as lt
    from public.noise_minute nm
    where nm.station_id = p_station
      and nm.minute_start >= (p_from::timestamp + interval '7 hours') at time zone 'America/Denver'
      and nm.minute_start <  ((p_to + 1)::timestamp + interval '7 hours') at time zone 'America/Denver'
  ),
  t as (
    select (lt - interval '7 hours')::date as d,
           case when extract(hour from lt) >= 7 and extract(hour from lt) < 19 then 'day'
                when extract(hour from lt) >= 19 and extract(hour from lt) < 22 then 'evening'
                else 'night' end as period,
           n, laeq, lceq, sec_a, sec_lf
    from m
  ),
  p as (
    select d, period, sum(n)::float8 as n,
           10 * log(sum(n * power(10::float8, laeq / 10.0)) / sum(n)) as la,
           10 * log(sum(n * power(10::float8, lceq / 10.0)) / sum(n)) as lc,
           sum(sec_a) as sec_a, sum(sec_lf) as sec_lf
    from t group by 1, 2
  ),
  w as (
    select d,
           max(la) filter (where period = 'day') as ld, max(la) filter (where period = 'evening') as le,
           max(la) filter (where period = 'night') as ln, max(lc) filter (where period = 'night') as lnc,
           coalesce(max(n) filter (where period = 'day'), 0) / (12 * 3600 * 4.0) as cd,
           coalesce(max(n) filter (where period = 'evening'), 0) / (3 * 3600 * 4.0) as ce,
           coalesce(max(n) filter (where period = 'night'), 0) / (9 * 3600 * 4.0) as cn,
           sum(sec_a)::int as sec_a, sum(sec_lf)::int as sec_lf
    from p group by 1
  )
  select d, round(ld::numeric, 1)::real, round(le::numeric, 1)::real, round(ln::numeric, 1)::real,
         case when ld is not null and le is not null and ln is not null then
           round((10 * log((12 * power(10::float8, ld / 10) + 3 * power(10::float8, (le + 5) / 10) + 9 * power(10::float8, (ln + 10) / 10)) / 24))::numeric, 1)::real
         end,
         round(cd::numeric, 3)::real, round(ce::numeric, 3)::real, round(cn::numeric, 3)::real,
         round(lnc::numeric, 1)::real, sec_a, sec_lf
  from w
  where d >= p_from and d <= p_to
  order by d;
$$;
grant execute on function public.research_daily(text, date, date) to anon, authenticated;

-- ===== CHECKS (run one at a time, without the leading "--") ==================================================================
-- After the Pi has run the new main.py for about 10 minutes (it uploads every 5 minutes):
--   select station_id, count(*) as minutes, min(minute_start), max(minute_start), round(avg(n)) as avg_readings
--   from public.noise_minute group by 1;
-- Hourly summary for the last day:
--   select * from public.research_hourly('meter-01', now() - interval '1 day', now());
-- Daily summary (Lday/Levening/Lnight/Lden) for the last week, once a few days are in:
--   select * from public.research_daily('meter-01', current_date - 7, current_date);
-- Events now carry their length and sound exposure:
--   select "timestamp", event_class, dba, dbc, duration_s, lae, lce from public.noise_logs
--   where event_class is not null order by "timestamp" desc limit 10;
--
-- RETENTION (only if storage gets tight; about 0.8 MB per monitor per day, about 3 GB a year with 11 monitors): keep the last year of minutes:
--   delete from public.noise_minute where minute_start < now() - interval '365 days';
