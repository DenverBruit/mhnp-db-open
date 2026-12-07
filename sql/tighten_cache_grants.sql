-- TIGHTEN CACHE GRANTS: the four cache tables and the Nov 15 backup table gave the public (anon) and signed-in (authenticated)
-- keys more than they use. Row-level security already stopped any change (the cache tables only have a SELECT rule, the backup
-- table has no rule at all), so nothing was exposed; this removes the extra permissions so nothing relies on that one layer.
--
-- WHAT TO RUN: paste this WHOLE file into the Supabase SQL editor and press Run. Safe to run again. No other step.
--
-- WHAT IT CHANGES (anon and authenticated only; the secret key and the database's own jobs are untouched):
--   burst_hourly_cache, burst_facts_cache, burst_night_cache, summary_cache
--       keep SELECT (the site reads them); lose INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
--   noise_hourly_delta_hist_backup_nov15
--       loses everything (private: no part of the site reads it; it can be dropped for good, see the note at the bottom)
-- WHY IT IS SAFE: the only things that write these tables are burst_cache_refresh() and summary_cache_refresh(), run by the
-- database's own scheduled jobs as the owner (neither is callable with the public or signed-in key). Checked Dec 1 2026.
--
-- UNDO: the commented block at the bottom puts the old permissions back (you should not need it).
-- Also found Dec 1 2026 while testing a restore: after a restore into a NEW project, every table comes back with the extra
-- TRUNCATE / REFERENCES / TRIGGER permissions for anon and authenticated; tidy_permissions.sql section 2 removes them (the
-- restore steps in the backup repo's README say to run it).

-- ===== the four cache tables: read only for the public =====================================================================
do $do$
declare t text;
begin
  foreach t in array array['burst_hourly_cache', 'burst_facts_cache', 'burst_night_cache', 'summary_cache'] loop
    if to_regclass('public.' || t) is not null then
      execute format('revoke all on public.%I from anon, authenticated', t);
      execute format('grant select on public.%I to anon, authenticated', t);
    end if;
  end loop;
  if to_regclass('public.noise_hourly_delta_hist_backup_nov15') is not null then
    revoke all on public.noise_hourly_delta_hist_backup_nov15 from anon, authenticated;
  end if;
end
$do$;

notify pgrst, 'reload schema';

-- Check: each row should show only SELECT for the four caches, and nothing for the backup table.
select table_name, grantee, string_agg(privilege_type, ', ' order by privilege_type) as privileges
from information_schema.role_table_grants
where table_schema = 'public' and grantee in ('anon', 'authenticated')
  and table_name in ('burst_hourly_cache', 'burst_facts_cache', 'burst_night_cache', 'summary_cache', 'noise_hourly_delta_hist_backup_nov15')
group by 1, 2 order by 1, 2;

-- ===== NOTE: the Nov 15 backup table ======================================================================================
-- noise_hourly_delta_hist_backup_nov15 was made before the baseline change and its own note said it could go after about
-- Nov 22 2026. This file only locks it; to remove it for good, run:  drop table public.noise_hourly_delta_hist_backup_nov15;

-- ===== UNDO (run only to put the old permissions back) ====================================================================
-- grant all on public.burst_hourly_cache, public.burst_facts_cache, public.burst_night_cache, public.summary_cache,
--   public.noise_hourly_delta_hist_backup_nov15 to anon, authenticated;
