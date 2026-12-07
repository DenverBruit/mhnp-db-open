-- EVENT BASELINE: the quiet level just before each event, so wind can be told apart from a passing vehicle.
--
-- WHY: wind across the microphone raises dBC much more than dBA, which looks like an intense rumble. On a busy street dBA is
-- never quiet, so one event's dBA alone can't show the difference. What does: whether dBA ROSE with the event. A passing
-- vehicle lifts dBA at least a little above the seconds before it; a gust of wind mostly lifts dBC alone.
-- So each event now also carries
--   base_dba / base_dbc   the median dBA and dBC of the quiet seconds just before the event (10 by default, at least 5,
--                         none older than a minute). Empty when there weren't enough quiet seconds, and for routine readings.
-- and the rise is simply  dba - base_dba  (and dbc - base_dbc).
--
-- ORDER DOESN'T MATTER: a Pi with the new main.py sends two extra fields; until this file has run, the database ignores them.
-- After this file has run, a Pi with the old main.py simply leaves them empty. Safe to run more than once.
--
-- Needs device_auth.sql (it replaces device_push_reading with the same function plus the two new fields).
-- Paste the whole file into the Supabase SQL editor and press Run.

alter table public.noise_logs add column if not exists base_dba real;
alter table public.noise_logs add column if not exists base_dbc real;
comment on column public.noise_logs.base_dba is 'Events only: median dBA of the quiet seconds just before the event (main.py EVENT_BASELINE_SECONDS). dba - base_dba = how much dBA rose.';
comment on column public.noise_logs.base_dbc is 'Events only: median dBC of the quiet seconds just before the event.';
grant select (base_dba, base_dbc) on public.noise_logs to anon, authenticated;   -- public like the other levels

-- Same as device_auth.sql's version, plus base_dba / base_dbc (kept only when both are present and in range).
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
  n   integer;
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
  -- the pre-event baseline is optional: a bad or missing pair is simply not stored (never a reason to refuse the event)
  begin
    ba := (p_row->>'base_dba')::real;
    bc := (p_row->>'base_dbc')::real;
  exception when others then
    ba := null; bc := null;
  end;
  if ba is null or bc is null or ba < 0 or ba > 160 or bc < 0 or bc > 160 or p_row->>'event_class' is null then
    ba := null; bc := null;
  end if;
  insert into public.noise_logs (station_id, "timestamp", dba, dbc, is_siren, event_class, audio_group, audio_labels, base_dba, base_dbc)
  values (d.station_id, ts, a, c,
          coalesce((p_row->>'is_siren')::boolean, false),
          nullif(left(p_row->>'event_class', 16), ''),
          null, null,   -- no sound labels are stored (label_privacy.sql)
          ba, bc)
  on conflict do nothing;                                                     -- a copy of a stored reading (device_auth.sql PART 2's index)
  get diagnostics n = row_count;
  return n > 0;
end
$fn$;

revoke all on function public.device_push_reading(text, jsonb) from public;
grant execute on function public.device_push_reading(text, jsonb) to anon, authenticated, service_role;

-- CHECK (run on its own after the Pi has run the new main.py for an hour or so). Events should start carrying a baseline,
-- and the typical dBA rise of rumbles in calm weather should be clearly above zero:
--
--   select event_class,
--          count(*) as events,
--          count(base_dba) as with_baseline,
--          round(percentile_cont(0.5) within group (order by dba - base_dba)::numeric, 1) as median_dba_rise,
--          round(percentile_cont(0.5) within group (order by dbc - base_dbc)::numeric, 1) as median_dbc_rise
--   from public.noise_logs
--   where event_class is not null and "timestamp" >= now() - interval '1 day'
--   group by 1 order by 1;
