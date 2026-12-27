-- REINDEX noise_logs (one-time tidy-up, Dec 27 2026; safe to run again whenever the indexes have swollen).
--
-- WHAT TO RUN: paste this WHOLE file into the Supabase SQL editor and press Run. It takes seconds. Then re-paste whats_installed.sql
-- so its report matches. Pick a quiet minute (not right at 10 PM or 7 AM): while an index is rebuilt, writes to noise_logs wait.
--
-- WHY: the nightly trim (noise-prune, noise_logs_retention.sql) deletes about 90% of the routine readings, scattered through the
-- table. The table's own space is reused, but the four indexes keep nearly empty pages and a vacuum does not give those back.
-- On Dec 27 2026: 53,000 live rows held 23 MB, and their indexes held 136 MB (the database was 408 MB of the free plan's 500 MB).
-- A fresh copy of the same indexes on a 5,600-row sample was about 1 MB, which scales to roughly 10 to 15 MB for the table,
-- so about 100 MB should come back. That is an estimate: the "after" lines below give the real number.
--
-- WHAT IT DOES: REINDEX builds each index again from the table's rows and swaps it in. No row is read differently, changed or
-- removed. The unique index (noise_logs_no_copies_idx) already holds, so its rebuild succeeds; if anything did fail, the old
-- index would stay as it was. While it runs the database needs a little extra room (a new index exists beside the old one:
-- about 10 to 15 MB). The shrink shows on disk at once.
--
-- WATCH FOR: the bloat comes back slowly, because the trim keeps deleting. Look at the "size check" below (or the line for this file
-- in whats_installed()) about once a week. If the indexes are again several times the size of the data, run this file again.
-- Dec 27 2026: noise_logs_retention.sql now also does this REINDEX at the end of the nightly prune_noise_logs(), so once that file is
-- pasted this one is only needed for a manual rebuild.

-- ===== 1. size check BEFORE (read-only; note the numbers) =======================================================
select pg_size_pretty(pg_relation_size('public.noise_logs'))  as table_data,
       pg_size_pretty(pg_indexes_size('public.noise_logs'))   as indexes,
       (select reltuples::bigint from pg_class where oid = 'public.noise_logs'::regclass) as approx_rows,
       pg_size_pretty(pg_database_size(current_database()))   as whole_database;

-- ===== 2. rebuild the indexes =====================================================================================
reindex table public.noise_logs;

-- ===== 3. size check AFTER (read-only; compare with step 1) ========================================================
select pg_size_pretty(pg_relation_size('public.noise_logs'))  as table_data,
       pg_size_pretty(pg_indexes_size('public.noise_logs'))   as indexes,
       pg_size_pretty(pg_database_size(current_database()))   as whole_database;
