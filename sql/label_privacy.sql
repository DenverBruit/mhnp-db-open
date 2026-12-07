-- label_privacy.sql  (Dec 2 2026; applied to the live database Dec 2 2026)
-- Stops storing the sound-recognition model's labels and hides the stored ones from the public. Deletes nothing.
-- Also restores saving of base_dba, base_dbc, duration_s, lae and lce, which an older copy of device_push_reading replaced.
-- Then run whats_installed.sql. Run this again after re-running device_auth.sql, event_baseline.sql or research_data.sql
-- (their copies of device_push_reading also leave labels blank, but only the newest saves the event details).
-- Run the whole file once in the Supabase SQL editor. Safe to re-run. Needs the site change that took audio_group out of the CSV.

begin;

-- 1) New readings: keep the siren flag, drop the labels (meters need no update).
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
          null, null,                                                                 -- sound labels are no longer stored
          ba, bc, du, ea, ec)
  on conflict do nothing;                                                     -- a copy of a stored reading (device_auth.sql PART 2's index)
  get diagnostics n = row_count;
  return n > 0;
end
$fn$;
revoke all on function public.device_push_reading(text, jsonb) from public;
grant execute on function public.device_push_reading(text, jsonb) to anon, authenticated, service_role;

-- 2) The research view keeps its shape, with the sound source always blank.
create or replace view public.research_passes with (security_invoker = true) as
select p.station_id, p.start_at, p.peak_at,
       p.max_dba, p.dbc_at_max_dba, p.max_dbc, p.dba_at_max_dbc,
       round((p.max_dbc - p.dba_at_max_dbc)::numeric, 1)::real as bass_gap_at_max_dbc,
       p.duration_s, p.seconds, p.lae, p.lce, p.base_dba, p.base_dbc,
       p.is_event,
       e."timestamp" as event_at, e.event_class,
       case e.event_class when 'A' then 'Very loud' when 'LF' then 'Intense rumble'
                          when 'A_LF' then 'Very loud + intense rumble' end as category,
       e.is_siren, null::text as audio_group, coalesce(e.n, 0)::int as events_in_pass,
       (extract(hour from coalesce(p.peak_at, p.start_at) at time zone 'America/Denver') >= 22
        or extract(hour from coalesce(p.peak_at, p.start_at) at time zone 'America/Denver') < 7) as quiet_hours,
       p.ended
from public.noise_passes p
left join lateral (
  select l."timestamp", l.event_class, l.is_siren, count(*) over () as n
  from public.noise_logs l
  where l.station_id = p.station_id and l.event_class is not null
    and l."timestamp" >= p.start_at - interval '1 second'
    and l."timestamp" <  p.start_at + make_interval(secs => coalesce(p.seconds, ceil(p.duration_s)::int, 30) + 1)
  order by case l.event_class when 'A_LF' then 3 when 'A' then 2 else 1 end desc, l.dbc desc
  limit 1
) e on true;

-- 3) The public can read every column of noise_logs except the labels and their old copies.
revoke select on public.noise_logs from anon, authenticated;
grant select (id, "timestamp", dba, dbc, peak_dba, station_id, is_siren, is_exceedance, siren_detected, delta, event_class,
              base_dba, base_dbc, duration_s, lae, lce) on public.noise_logs to anon, authenticated;

-- 4) The unused "what made the noise" function reads the labels, so close it too.
revoke execute on function public.audio_group_counts(text, integer) from public, anon, authenticated;

commit;
