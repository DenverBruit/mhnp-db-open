-- REMOVE UNUSED (one-time tidy-up, Dec 6 2026): drops two tables nothing reads.
--
-- WHAT TO RUN: paste this WHOLE file into the Supabase SQL editor once. Safe to run again (it only drops what is still there).
-- Then re-paste whats_installed.sql so its report matches.
--
--   public.noise_hourly_delta_hist_backup_nov15   a safety copy (1,144 rows) made Nov 15 before the baseline change; its own note said
--                                                 it could go after about Nov 22. No view, function, key or site page uses it.
--   public.audio_samples                          232 rows from Oct 4 to 5 2026 (numbers describing each event's sound, never audio),
--                                                 kept for training a vehicle classifier that was not pursued. The owner does not need them.
--
-- WHAT STAYS: the monitor's optional AUDIO_CAPTURE setting is off by default and nothing sets it; with the table gone, a monitor that
-- turned it on would get a "table is missing" warning and keep its samples in a local file (see mhnp-pi main.py), so nothing breaks.
-- audio_samples.sql stays in the repo as the way to bring the table back; device_push_audio_sample() stays as it was.
--
-- CHECKED before this file was written (live database, Dec 6 2026): no foreign keys point at either table, no view depends on either,
-- and the only functions that mention them are device_push_audio_sample() and whats_installed().
-- UNDO: audio_samples.sql recreates the empty table; the 232 old rows are not kept (they are in the nightly backups for 90 days).

drop table if exists public.noise_hourly_delta_hist_backup_nov15;
drop table if exists public.audio_samples;

notify pgrst, 'reload schema';
