-- REPORT_STATS: answering Supabase's "Security Definer View" warning on public.report_stats.
--
-- WHAT YOU HAVE (from your query result): report_stats is a view that counts the completed rows of pending_reports for each station:
--     select station_id, count(*) as total_submitted from pending_reports where status = 'completed' group by station_id
-- Because the view runs as its creator, the public key can read those counts even though it cannot read pending_reports. That is
-- what the Advisor flags. The view returns only a station name and a number (the "311 reports filed" total the site already shows),
-- and a view with a GROUP BY cannot be written to, so nothing is leaking. Two small things are worth fixing:
--   * the public key has been given every right on the view (Supabase's default), when it only needs to read it;
--   * the view bypasses the security rules instead of the rules saying plainly what the public may see.
--
-- CHOOSE ONE:
--   A) The quick, risk-free tidy-up (PART A). Do this first. It does not clear the Advisor warning; it removes the extra rights.
--   B) The complete fix (PART B). It makes the public's right to count completed reports an explicit rule, switches the view to
--      run as the person asking, and clears the warning. It includes everything in A. It checks itself and changes NOTHING if any
--      check fails (see below). I could not run it against a real Postgres from here, so run it at a quiet time and read the result.
--
-- Please do NOT test by pressing the site's 311 button: that files a real report. PART B tests the same step itself, and undoes it.
--
-- A FIRST RUN OF THIS SCRIPT STOPPED WITH: column "timestamp" of relation "pending_reports" does not exist. The check worked: it changed nothing
-- and it found a separate problem. The site's 311 button was sending a "timestamp" field that the table does not have, and Supabase's API
-- refuses a field the table lacks (HTTP 400), so the button very probably could not queue a report. The page now sends only the station
-- (the table fills in the time and status itself), and the check below sends exactly that. Publish the new index.html as well.
--
-- A SECOND RUN STOPPED WITH: cannot update view "report_stats" (Views containing GROUP BY are not automatically updatable). That was the very
-- last check, and it was badly designed, not a problem with your database: every check before it had passed (the totals, the snapshot,
-- the 311 request carrying only the station, and the other columns staying private). It also confirms nobody can write to this view.
-- The last check now looks at the view's rights directly instead of trying an update.
--
-- OPTIONAL, BEFORE YOU START: to see the table's real columns and rules, run this on its own and keep the answer (one row):
--   select (select jsonb_agg(jsonb_build_object('column', column_name, 'type', data_type, 'nullable', is_nullable, 'default', column_default) order by ordinal_position)
--             from information_schema.columns where table_schema = 'public' and table_name = 'pending_reports') as columns,
--          (select jsonb_agg(jsonb_build_object('policy', policyname, 'cmd', cmd, 'roles', roles, 'using', qual, 'check', with_check))
--             from pg_policies where schemaname = 'public' and tablename = 'pending_reports') as policies;

-- ======================================== PART A: remove the extra rights on the view ====================================
-- (Paste and run just these two lines. The Pis use the secret key, which these lines do not touch.)

revoke all on public.report_stats from anon, authenticated;
grant select on public.report_stats to anon, authenticated;


-- ======================================== PART B: the complete fix =======================================================
-- Paste everything from "begin;" to "commit;" and run it once. If the editor shows an error, NOTHING was changed: the first line of the
-- error says which check failed. (If it complains about an open transaction afterwards, run:  rollback;)
--
-- What it does, in order:
--   1. Stops if row level security is off on pending_reports (it should be on; if not, something else needs fixing first).
--   2. Lets the public key read two columns of pending_reports, station_id and status, and only the rows whose status is 'completed'.
--      That is exactly, and only, what the view counts. Every other column stays private.
--   3. Switches the view to run as whoever asks, so that rule is what lets the public count, and gives the public key read rights only.
--   4. Checks the result as the public key would see it, then rolls back the test row it used:
--        - the public can still read the same totals through the view (and through public_snapshot(), if you have run edge_snapshot.sql);
--        - the public can still INSERT a request into pending_reports the way the site's 311 button now does, with only the station (the test row is undone at once);
--        - the public can NOT read any other column of pending_reports, and has no right to change the view.
--      If any of these fails, the whole script is undone.

begin;

do $$
begin
  if not (select relrowsecurity from pg_class where oid = 'public.pending_reports'::regclass) then
    raise exception 'Row level security is OFF on public.pending_reports. Nothing was changed. Stop here and ask for help.';
  end if;
  if (select count(*) from information_schema.columns
       where table_schema = 'public' and table_name = 'pending_reports' and column_name in ('station_id', 'status')) <> 2 then
    raise exception 'public.pending_reports does not have both a station_id and a status column. Nothing was changed. Stop here and ask for help.';
  end if;
end
$$;

drop policy if exists "public can count completed reports" on public.pending_reports;
create policy "public can count completed reports"
  on public.pending_reports for select
  to anon, authenticated
  using (status = 'completed');

revoke select on public.pending_reports from anon, authenticated;
grant select (station_id, status) on public.pending_reports to anon, authenticated;

alter view public.report_stats set (security_invoker = true);
revoke all on public.report_stats from anon, authenticated;
grant select on public.report_stats to anon, authenticated;

do $$
declare
  expected bigint;
  seen     bigint;
  snap     bigint;
  sid      text;
begin
  -- what the totals should be, counted directly (this runs as the database owner)
  select count(*) into expected from public.pending_reports where status = 'completed';
  select id into sid from public.stations order by id limit 1;

  set local role anon;

  -- 1. the public can still read the totals through the view
  select coalesce(sum(total_submitted), 0)::bigint into seen from public.report_stats;
  if seen <> expected then
    raise exception 'The public would see a 311 total of % instead of %. Nothing was changed.', seen, expected;
  end if;

  -- 1b. and through the snapshot function used by /api/live, if it exists
  if to_regprocedure('public.public_snapshot()') is not null then
    execute 'select coalesce((public.public_snapshot() ->> ''total_311'')::bigint, 0)' into snap;
    if snap <> expected then
      raise exception 'public_snapshot() would report a 311 total of % instead of %. Nothing was changed.', snap, expected;
    end if;
  end if;

  -- 2. the public can still queue a 311 request the way the site now does, with only the station (this test row is undone straight away)
  begin
    insert into public.pending_reports (station_id) values (sid);
    raise exception 'selftest-ok';
  exception when others then
    if sqlerrm <> 'selftest-ok' then
      raise exception 'The site''s 311 button would not work (a request carrying only the station failed with: %). Nothing was changed. Send me this message and the columns query above.', sqlerrm;
    end if;
  end;

  -- 3. the public can NOT read any other column of pending_reports
  begin
    perform id from public.pending_reports limit 1;
    raise exception 'The public key can still read other columns of pending_reports. Nothing was changed.';
  exception when insufficient_privilege then
    null;
  end;

  -- 4. the public has no right to change the view. (Trying an UPDATE would not tell us: this view has a GROUP BY, so Postgres refuses
  --    any update of it with "cannot update view" before it even looks at rights. So the rights are checked directly.)
  if has_table_privilege('anon', 'public.report_stats', 'INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
     or has_table_privilege('authenticated', 'public.report_stats', 'INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER') then
    raise exception 'The public key still has more than read rights on report_stats. Nothing was changed.';
  end if;
  if not has_table_privilege('anon', 'public.report_stats', 'SELECT') then
    raise exception 'The public key can no longer read report_stats. Nothing was changed.';
  end if;

  reset role;
end
$$;

notify pgrst, 'reload schema';

commit;

-- ======================================== AFTER: how to check =============================================================
-- 1. Supabase > Advisors: the "Security Definer View" issue should be gone (the page may need a refresh).
-- 2. The site's "311 reports filed" total should be unchanged, and so should this (run it on its own):
--      select public.public_snapshot() -> 'total_311';
--
-- ======================================== TO UNDO PART B ==================================================================
--   alter view public.report_stats set (security_invoker = false);
--   drop policy if exists "public can count completed reports" on public.pending_reports;
--   grant select on public.pending_reports to anon, authenticated;
--   notify pgrst, 'reload schema';
