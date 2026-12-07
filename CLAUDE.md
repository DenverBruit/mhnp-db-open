# mhnp-db-open: notes for working in this repo

## Where things live
- This repo: `sql/` (the database), `tests/` (Pi, classifier, device-auth, 311-filer and SQL tests).
- `DenverBruit/mhnp-pi-open`: the meter code. The tests need it checked out next to this repo (or `MHNP_PI=...`).
- The project's website and its tests are in private repos and are not part of this one.

## Working rules
- SQL files are pasted whole into the Supabase SQL editor: keep them idempotent, commented, and say at the top what to run and in what
  order. When several parts change: database first, then meters, then website.
- New tables get no Data API access until granted: in the same file, enable RLS, then
  `select public.grant_api_access('public.<table>'[, '{...}']);`, then the policies. Add each new file to `whats_installed.sql`.
- Never commit secrets or a host's real address or exact coordinates (placeholders: `1234 Federal Blvd`, map pin W 35th Ave & Federal Blvd).
- Keep the counting logic and its explanation in step: if a rule changes, update the comments at the top of the SQL file and the test.

## Tests
- `python tests/run_all.py [suite ...]` runs everything (needs `../mhnp-pi`, or `MHNP_PI`). Run it before pushing changes to either repo.
- Paths in test files are written `/MHNP/src/...` (code from the two repos), `/MHNP/tests/...` and `/MHNP/tmp/...` (scratch). The runner builds
  `.work/` (gitignored) and substitutes the real path. Write new tests the same way and add them to `TESTS_LIST` in `run_all.py`.
- Status per test in `TESTS_LIST`: `ok`, `stale` (known out of date, reason given) or `skip`. Only FAIL fails the run.
- `tests/fakedb.py` is the shared fake database for Pi tests: it answers the `device_*` calls with the same rules as the SQL and can
  simulate outages; `tests/pi/test_fakedb.py` checks it against the SQL signatures. Use it for any new Pi test (`main.sb = FakeDB()`).
- Merge order: if a test here depends on a change in `mhnp-pi-open`, merge that PR first (CI checks out the other repo's latest `main`).
