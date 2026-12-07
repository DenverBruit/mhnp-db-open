-- AUDIO SAMPLES: a private table where a monitor can keep NUMBERS that describe each loud event's sound, so a better vehicle classifier
-- (starting with motorcycles) can be trained on your own sensor. It holds no audio: nothing in it can be played back as sound.
-- Each row has the model's 1,024-number description of the sound (packed into 8-bit numbers), nine octave-band levels, the loudness,
-- how much of the signal clipped, and the guess the monitor made at the time. It also has a low-frequency fingerprint, because the
-- model cannot hear below 125 Hz and a vehicle's engine rhythm lives down there: third-octave levels from 20 Hz to 8 kHz, a 2 Hz-step
-- spectrum from 20 to 250 Hz with its strongest line, and how loud the rumble, middle and high ranges were every 0.1 s.
-- A row is about 7 KB, so 1,000 rows is about 7 MB.
--
-- The monitor only sends rows while AUDIO_CAPTURE=1 is set in its .env file (the default is off). Switch it off again when you have
-- enough, and delete the rows (Step 4). You can paste this WHOLE file: it only creates the table, and nothing else.

-- ===== PART 1: the table =============================================================================================================
create table if not exists public.audio_samples (
  id           bigint generated always as identity primary key,
  created_at   timestamptz not null default now(),
  station_id   text not null,
  event_ts     timestamptz not null,                 -- the same time as the event's row in noise_logs
  dba          real,
  dbc          real,
  event_class  text,
  feature_kind text not null check (feature_kind in ('embedding', 'scores')),   -- the model's 1024 numbers, or its 521 class scores
  feature_dim  integer not null,
  features     jsonb not null,                       -- {"v", "frames", "data": {"mean", "last", "prev"}, "scales": {...}, "lowfreq": {...}}: 8-bit numbers as text, plus the fingerprint
  bands_db     jsonb,                                -- nine octave bands, 22 Hz to 8 kHz, in dB relative to full scale
  rms_dbfs     real,
  peak         real,
  clip_frac    real,                                 -- share of samples at or near full scale (the microphone clipping)
  audio_group  text,                                 -- what the monitor called it at the time
  peak_scores  jsonb
);
create index if not exists audio_samples_station_ts_idx on public.audio_samples (station_id, event_ts);

-- Private: only the secret key (which the monitors use) and the dashboard can read or write it. The public key gets nothing.
alter table public.audio_samples enable row level security;
revoke all on public.audio_samples from anon, authenticated;

-- ===== STEPS: run these one at a time, in a fresh editor tab each time. Copy a statement WITHOUT the leading "--". =====================
-- Step 1: turn capture on for a monitor: add AUDIO_CAPTURE=1 to its .env file, copy the new main.py and siren_detector.py over, and restart it.
--         The log should say "AUDIO_CAPTURE is ON". The monitor also keeps a copy in audio_samples.jsonl next to main.py.
-- Step 2: check that samples are arriving (run it a few minutes after the first loud events):
--   select station_id, count(*) as samples, min(event_ts) as first, max(event_ts) as last, feature_kind, pg_size_pretty(sum(pg_column_size(t.*))::bigint) as size
--   from public.audio_samples t group by station_id, feature_kind order by 1;
-- Step 3: after your spotter sessions, export for training. The editor shows only 100 rows unless told otherwise, so the limit is explicit.
--   Press Download CSV and send me the file together with the spotter CSVs. Change the times to cover your sessions, in UTC.
--   select event_ts, station_id, dba, dbc, event_class, feature_kind, feature_dim, features, bands_db, rms_dbfs, peak, clip_frac, audio_group, peak_scores
--   from public.audio_samples
--   where station_id = 'meter-01' and event_ts >= '2026-10-04 00:00:00+00' and event_ts < '2026-10-06 00:00:00+00'
--   order by event_ts
--   limit 5000;
-- Step 4: when you are done, switch capture off (remove AUDIO_CAPTURE=1 from the .env file and restart the monitor) and clear the table:
--   delete from public.audio_samples;
