-- SUMMARY CACHE: the site-wide 14-day totals and the rumble comparison, worked out every 10 minutes so no visitor waits on them.
--
-- WHY (Nov 23 2026): two of the site's questions to the database cover every monitor at once, so they get slower with each
-- monitor added, and Supabase stops any public request after 3 seconds (statement_timeout of the anon role):
--   public_summary(14)   Key Findings, Streets We Monitor, the council email, the share-of-traffic line (through the
--                        Cloudflare function /api/summary). Since Nov 15: 0.4 s typical, 1.1 s at worst, with one monitor.
--   rumble_compare(3)    the "rumble hides in dBA" card. 0.9 s typical, 1.6 s at worst, with one monitor.
-- With two or three monitors their worst cases would near the limit. The other slow-ish questions are per monitor (the heat
-- map's events_by_hour, 0.2 s typical) and don't grow with more monitors, or are already cached (burst_cache.sql).
--
-- WHAT IT DOES (same names, same answers; nothing changes on the site or in the Cloudflare functions):
--   The full calculations move to public_summary_compute() and rumble_compare_compute() (the functions as they were, renamed).
--   summary_cache          one row per saved answer: 'public_summary_14' and 'rumble_compare_3', with when it was worked out.
--   summary_cache_refresh() works both out and saves them; the 'summary-cache' job runs it every 10 minutes (at 4, 14, 24 ...).
--   public_summary(n) and rumble_compare(n) become small wrappers: they hand back the saved answer when it is under 30 minutes
--   old and asked for the same window (14 days; 3 days), and otherwise work it out on the spot as before. So if the job ever
--   stops, the site keeps working exactly as it did before this file.
--
-- IF weather_counts.sql, edge_snapshot.sql OR rumble_compare.sql IS PASTED AGAIN: it puts the full calculation back under the
-- public name (the site still works, just without the cache). Paste this file again afterwards: it notices, makes that new
-- version the _compute one (replacing the old copy) and puts the wrapper back.
--
-- RUN: paste this whole file into the Supabase SQL editor and run it once. Safe to run again. The last line fills the cache.
-- NEEDS: weather_counts.sql (the current public_summary and rumble_compare), api_grants.sql (grant_api_access), pg_cron.

-- ===== the table ===========================================================================================================
create table if not exists public.summary_cache (
  name         text        primary key,                -- 'public_summary_14', 'rumble_compare_3'
  body         jsonb       not null,                   -- the saved answer, exactly as the function returns it
  computed_at  timestamptz not null default now()
);
alter table public.summary_cache enable row level security;
select public.grant_api_access('public.summary_cache', '{select}');
drop policy if exists "public can read summary cache" on public.summary_cache;
create policy "public can read summary cache" on public.summary_cache for select to anon, authenticated using (true);

-- ===== move the full calculations aside (only when the public name holds a full version, not the wrapper) =================
do $$
begin
  if not exists (select 1 from pg_proc p join pg_namespace s on s.oid = p.pronamespace
                 where s.nspname = 'public' and p.proname = 'public_summary' and p.prosrc like '%summary_cache%') then
    drop function if exists public.public_summary_compute(int);
    alter function public.public_summary(int) rename to public_summary_compute;
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace s on s.oid = p.pronamespace
                 where s.nspname = 'public' and p.proname = 'rumble_compare' and p.prosrc like '%summary_cache%') then
    drop function if exists public.rumble_compare_compute(integer);
    alter function public.rumble_compare(integer) rename to rumble_compare_compute;
  end if;
end
$$;

-- ===== the wrappers under the public names ==================================================================================
create or replace function public.public_summary(p_days int default 30)
returns jsonb
language sql
stable
security invoker
set search_path = public
as $$
  -- the saved answer when it is fresh and for the same window (reads summary_cache); otherwise the full calculation
  select coalesce(
    (select c.body from public.summary_cache c
      where c.name = 'public_summary_' || least(greatest(coalesce(p_days, 30), 1), 90)
        and c.computed_at > now() - interval '30 minutes'),
    public.public_summary_compute(p_days));
$$;
grant execute on function public.public_summary(int) to anon, authenticated;

create or replace function public.rumble_compare(p_days integer default 3)
returns table (
  station_id  text,
  routine_n   bigint,
  traffic_dba numeric,
  traffic_dbc numeric,
  rumble_n    bigint,
  rumble_dba  numeric,
  rumble_dbc  numeric
)
language plpgsql
stable
security invoker
set search_path = public
as $fn$
declare
  saved jsonb;
begin
  -- the saved answer (summary_cache) when it is fresh and for the 3 days the page asks for; otherwise the full calculation
  if greatest(1, least(coalesce(p_days, 3), 3)) = 3 then
    select c.body into saved from public.summary_cache c
     where c.name = 'rumble_compare_3' and c.computed_at > now() - interval '30 minutes';
  end if;
  if saved is not null then
    return query
      select x.station_id, x.routine_n, x.traffic_dba, x.traffic_dbc, x.rumble_n, x.rumble_dba, x.rumble_dbc
      from jsonb_to_recordset(saved) as x(station_id text, routine_n bigint, traffic_dba numeric, traffic_dbc numeric,
                                          rumble_n bigint, rumble_dba numeric, rumble_dbc numeric)
      order by 1;
  else
    return query select * from public.rumble_compare_compute(p_days);
  end if;
end
$fn$;
revoke all on function public.rumble_compare(integer) from public;
grant execute on function public.rumble_compare(integer) to anon, authenticated;

-- ===== the refresh ==========================================================================================================
-- 14 days is SUMMARY_DAYS on the site and RPC_ARGS in functions/api/summary.js; 3 days is VR_DAYS (routine readings are kept 72 h).
create or replace function public.summary_cache_refresh()
returns text
language plpgsql
set search_path = public
as $fn$
declare
  t timestamptz := now();
begin
  insert into public.summary_cache (name, body, computed_at)
  values ('public_summary_14', public.public_summary_compute(14), t)
  on conflict (name) do update set body = excluded.body, computed_at = excluded.computed_at;

  insert into public.summary_cache (name, body, computed_at)
  values ('rumble_compare_3', coalesce((select jsonb_agg(to_jsonb(r) order by r.station_id) from public.rumble_compare_compute(3) r), '[]'::jsonb), t)
  on conflict (name) do update set body = excluded.body, computed_at = excluded.computed_at;

  return 'summary cache: refreshed public_summary_14 and rumble_compare_3';
end
$fn$;
revoke all on function public.summary_cache_refresh() from public, anon, authenticated;

-- Ask the API layer to notice the changed functions right away.
notify pgrst, 'reload schema';

-- ===== the job ==============================================================================================================
select cron.schedule('summary-cache', '4-59/10 * * * *', 'select public.summary_cache_refresh()')
where not exists (select 1 from cron.job where jobname = 'summary-cache');
-- check it:  select jobname, schedule, command, active from cron.job where jobname = 'summary-cache';
-- stop it:   select cron.unschedule('summary-cache');   (the site then works the numbers out on the spot, as before)

-- ===== fill it now ==========================================================================================================
select public.summary_cache_refresh();
