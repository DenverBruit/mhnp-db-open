-- ADVISOR FIXES (Nov 14 2026): two small database clean-ups from Supabase's checks.
--
-- 1. Pin the search path on public._device_may_file (Supabase flagged it as having none). The function only compares
--    columns of the row it is given, so behaviour does not change. (Already applied Nov 14 2026; repeating it is harmless.)
-- 2. Drop the duplicate "stations" read policy. stations had two read rules: "public can read active stations"
--    (active rows only) and "Allow public read access" (every row, for everyone). The second made the first pointless and
--    let the public key read the inactive bench-test station ("Bench test (not public)"). After this, the public sees only
--    active stations, which is every real meter, so the map does not change. The Pis use the device_* functions and do
--    not depend on this policy.
--
-- RUN: paste the WHOLE file into the Supabase SQL editor, once. Safe to run again. Nothing else needs to run first or after.
-- CHECK: re-run the Security advisor ("Function Search Path Mutable" gone), then reload the live map and any admin page
--        that lists stations, and confirm all meters still show. To undo part 2, run the UNDO line below.

alter function public._device_may_file(public.devices, text) set search_path = public;

drop policy if exists "Allow public read access" on public.stations;

notify pgrst, 'reload schema';

-- ===== UNDO for part 2 (without the leading "--") ==========================================================================
-- create policy "Allow public read access" on public.stations for select to public using (true);
