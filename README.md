# mhnp-db-open: the Mile High Noise Project's database and tests

The database definition (Supabase / Postgres) behind the Mile High Noise Project's monitors, and the tests for it and for
the meter code. Published so that researchers, city staff and anyone else can check how the numbers are made.

| Folder | What's in it |
|---|---|
| `sql/` | Supabase migrations and tools, run in the Supabase SQL editor. Each file is idempotent and explains itself at the top. This is where an event is counted, where wind and rain readings are set aside, and where the access rules (row-level security and grants) live. |
| `research/` | Worked calculations behind figures on the site, with their method and limits. `federal-bass-gap/`: how much bass the average vehicle makes, worked out from the federal traffic noise model. `tires-vs-engine/`: how much of a typical car's sound is tires and how much is engine and exhaust, in dBA and dBC. |
| `tests/` | Tests for the Pi code (`tests/pi`, `tests/classifier`, `tests/device_auth`), the 311 filer (`tests/m311`) and the SQL (`tests/sql`). One command runs them (below). |

Companion repo: **`mhnp-pi-open`**, the code that runs on every meter. The project's website is not part of these repos.

## How events are counted

An extremely loud vehicle is a sustained event at 85+ dBA, or 85+ dBC with dBC more than 15 dB above dBA, measured about 50 ft
from the lane. Readings in high wind or rain are set aside. No audio is recorded or stored. The full rules are on
milehighnoiseproject.org (How the Monitors Work); the code that applies them is in `mhnp-pi-open` (`main.py`) and in `sql/`.

## Running the tests

```bash
git clone https://github.com/DenverBruit/mhnp-db-open mhnp-db
git clone https://github.com/DenverBruit/mhnp-pi-open mhnp-pi        # next to this one
cd mhnp-db && pip install -r tests/requirements.txt && python -m playwright install chromium
python tests/run_all.py            # everything (about 5 minutes)
python tests/run_all.py pi sql     # just some suites; --list shows them all
```

It needs `mhnp-pi` cloned next to this repo (or `MHNP_PI=/path/to/mhnp-pi`). Each test shows PASS or FAIL. STALE means a test
written against older code (listed with the reason in `run_all.py`); it doesn't fail the run. SKIP means something is missing
here (for example a real Postgres). The SQL tests translate the migrations to SQLite; a few extra checks need PGlite or a real Postgres.

## Using the SQL

Applying a file here changes nothing on its own: it only takes effect when it is run in a Supabase SQL editor. Run them in
the order `sql/whats_installed.sql` lists, and check what's installed with `select * from public.whats_installed();`.
Everything is written for one project's setup (Denver, one station table, a device token per meter); expect to adapt it.

## About this repo

- **Published as-is.** A one-person project in testing. There is no support, no help porting it to other cities, and pull requests
  may not be reviewed. Bug reports about how events are counted are welcome (Issues). Security problems: see `SECURITY.md`.
- **Not legal evidence.** The readings document a pattern. They are not evidence about any single vehicle.
- **License.** Apache-2.0 (`LICENSE`, `NOTICE`). The names "Mile High Noise Project" and "MHNP" and the logos are not covered by that
  license: forks should use their own name. The data the project publishes is CC BY 4.0 (see milehighnoiseproject.org).
- **Privacy.** Hosts are never named and monitors are shown only by corridor. Please don't try to work out where meters are.

## Rules for this repo

- Never commit secrets: Supabase keys, device tokens, database passwords, bot tokens, passphrases. `.gitignore` blocks the usual files.
- Never commit a host's real address or exact coordinates. Examples and tests use placeholders (for example `1234 Federal Blvd`).
