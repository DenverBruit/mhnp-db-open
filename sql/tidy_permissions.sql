-- TIDY PERMISSIONS: removes leftover access rules, permissions and functions that nothing uses.
--
-- WHY: none of these could be used against the site on Oct 30 2026, but each one was a trap for later: a dead rule that would
-- come alive if a permission were ever granted by mistake, or a permission no part of the project needs. Checked against
-- everything that talks to the database: the website (index.html, host.html, lab.html, spotter.html, data-access.html),
-- the Cloudflare functions (functions/api), the Pis (main.py, denver_311.py, siren_detector.py) and every database function.
--
-- WHAT IT DOES
--   1. Drops dead row rules (policies):
--        noise_logs       "Allow public insert noise_logs", "Allow anonymous inserts"   (Pis send through device_push_* now)
--                         "Allow public read access on noise_logs"                     (duplicate of "Allow public read noise_logs")
--        pending_reports  "Allow update reports"     (let anyone change any report)
--                         "Allow anon read reports"  (let anyone see the station and status of every report; the site only
--                                                     needs completed ones, which "public can count completed reports" covers)
--        devices          "Allow anon read devices"
--   2. Removes permissions nothing uses: TRUNCATE, TRIGGER and REFERENCES for the public (anon) and signed-in (authenticated)
--      roles on every table and view; write permissions on the research views; write permissions on stations for signed-in users.
--   3. Drops two unused functions:
--        get_311_counts_by_station()   unused; ran with owner rights and counted every 311 report, finished or not
--        weather_is_bad(real,real,real) the old hourly wind/rain rule, replaced by weather_slot_reason() (weather_15min.sql)
--      and gives the remaining helpers a fixed search path (Supabase advisor warning).
-- KEPT: the device_* functions (the Pis need them; each checks the Pi's token), the contact / host / 311 form inserts (guarded by
-- their triggers), the read rules the site uses, and the stations read rules (your call: see the note at the end).
-- NOTE: Supabase gives new tables the default permissions again. Files that create tables already revoke them
-- (revoke all ... then grant select); keep doing that.
--
-- INSTALLED Oct 30 2026 (applied directly). Safe to run again. UNDO section at the bottom.

-- ===== 1. dead row rules ===================================================================================================
drop policy if exists "Allow public insert noise_logs"         on public.noise_logs;
drop policy if exists "Allow anonymous inserts"                on public.noise_logs;
drop policy if exists "Allow public read access on noise_logs" on public.noise_logs;
drop policy if exists "Allow update reports"                   on public.pending_reports;
drop policy if exists "Allow anon read reports"                on public.pending_reports;
drop policy if exists "Allow anon read devices"                on public.devices;

-- ===== 2. permissions nothing uses =========================================================================================
do $do$
declare r record;
begin
  for r in select c.relname from pg_class c
           where c.relnamespace = 'public'::regnamespace and c.relkind in ('r', 'v', 'm', 'p')
  loop
    execute format('revoke truncate, trigger, references on public.%I from anon, authenticated', r.relname);
  end loop;
end
$do$;
revoke insert, update, delete on public.research_passes, public.research_passes_normalized from anon, authenticated;
revoke insert, update, delete on public.stations from authenticated;

-- ===== 3. unused functions, fixed search paths =============================================================================
drop function if exists public.get_311_counts_by_station();
drop function if exists public.weather_is_bad(real, real, real);
alter function public._is_public_request()   set search_path = public;
alter function public.weather_acoustic_on()  set search_path = public;
alter function public.weather_slot_of(timestamptz) set search_path = public;

notify pgrst, 'reload schema';

-- ===== NOTE: stations =======================================================================================================
-- stations has two read rules: "public can read active stations" (is_active) and "Allow public read access" (all rows).
-- Left as is. All 12 stations are active today, so dropping the second changes nothing now; later it would decide whether a
-- retired monitor (is_active false) still appears on the map. To hide retired monitors:
--   drop policy "Allow public read access" on public.stations;

-- ===== UNDO (one block at a time, without the leading "--") ================================================================
-- create policy "Allow public insert noise_logs" on public.noise_logs for insert to public with check (true);
-- create policy "Allow anonymous inserts" on public.noise_logs for insert to public with check (true);
-- create policy "Allow public read access on noise_logs" on public.noise_logs for select to anon using (true);
-- create policy "Allow update reports" on public.pending_reports for update to public using (true);
-- create policy "Allow anon read reports" on public.pending_reports for select to public using (true);
-- create policy "Allow anon read devices" on public.devices for select to public using (true);
-- grant truncate, trigger, references on public.noise_logs, public.devices, public.pending_reports to anon, authenticated;
-- grant insert, update, delete on public.stations to authenticated;
-- create or replace function public.weather_is_bad(p_wind real, p_gust real, p_precip real) returns boolean language sql immutable
--   as $$ select coalesce(p_wind, 0) >= 11 or coalesce(p_gust, 0) >= 30 or coalesce(p_precip, 0) >= 0.2 $$;
-- create or replace function public.get_311_counts_by_station() returns table(station_id text, total_reports bigint)
--   language sql security definer as $$ select station_id, count(*) as total_reports from pending_reports group by station_id $$;
