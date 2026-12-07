Tests for device_auth.sql and the token-based main.py (Oct 9 2026). Run against a local Postgres 16 + PostgREST 12:
base.sql is a stand-in for the Supabase tables and roles; load it, then device_auth.sql, start PostgREST on :3999 with
db-anon-role = anon, issue a token into $S/tok1, and run test_main.py / test_resync.py with S=<dir with tok1 and stubs/>.
stubs/ holds a fake smbus2 and flask_socketio. Paths are sandbox-specific, like the other tests here.
