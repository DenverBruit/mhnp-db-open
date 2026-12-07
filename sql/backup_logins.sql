-- BACKUP LOGINS: two small database logins for the nightly backup (DenverBruit/mhnp-backups), so the backup no longer needs
-- the full-power "postgres" login. Written Dec 2 2026.
--
-- WHAT TO RUN: paste this WHOLE file into the Supabase SQL editor and press Run (safe to run again), then do the two password
-- steps in the "PASSWORDS" block at the bottom (they are NOT in this file, so no password is ever saved in the repo).
-- Then follow the steps in the backup repo's README, "Smaller keys for the backup", and re-paste whats_installed.sql.
--
-- WHAT IT SETS UP
--   1. backup_dump  (made here; modelled on the read-only login Supabase ships, supabase_read_only_user, whose password Supabase does
--      not let you set). It is the dump login: it can read every table, including the login data (auth), and nothing else. It
--      cannot insert, change, delete or create anything, and its sessions are read-only by default. It gets this from three things:
--      membership of pg_read_all_data (read every table), the bypass-row-level-security flag (the dump must see every row), and
--      default_transaction_read_only=on.
--   2. backup_reporter  (made here). The only thing it can do is run record_backup(), which writes the one row that the admin
--      page's Backups card reads ("last good backup"). It can read nothing. Without a login of this kind the check-in would need
--      the full postgres login again, because the read-only login cannot write.
--
-- WHAT A LEAKED COPY CAN DO (the point of this change)
--   backup_dump:     copy the data (a backup login has to be able to), but not change or delete anything.
--   backup_reporter: call record_backup(), which can only make the Backups card say "ok" or "failed". Nothing else.
--   (The old postgres login could do anything, including wiping the live database. After this change it is no longer needed by
--   GitHub at all: the old SUPABASE_DB_URL secret was deleted Dec 3 2026 after the nightly run worked with the new two.)
--
-- UNDO: the commented block at the very bottom.

-- ===== 1. the reporter login =====================================================================================================
do $do$
begin
  if not exists (select 1 from pg_roles where rolname = 'backup_reporter') then
    create role backup_reporter login nosuperuser nocreatedb nocreaterole noinherit noreplication nobypassrls connection limit 3;
  end if;
end
$do$;

-- start from nothing, then give back exactly what it needs
revoke all on schema public from backup_reporter;
revoke all on all tables    in schema public from backup_reporter;
revoke all on all functions in schema public from backup_reporter;
grant usage on schema public to backup_reporter;                       -- needed only to find the function by name
grant execute on function public.record_backup(boolean, bigint, text) to backup_reporter;

alter role backup_reporter set statement_timeout = '10s';              -- it only writes one row

-- ===== 2. the dump login ========================================================================================================
do $do$
begin
  if not exists (select 1 from pg_roles where rolname = 'backup_dump') then
    create role backup_dump login nosuperuser nocreatedb nocreaterole noinherit noreplication bypassrls connection limit 3;
  end if;
end
$do$;
alter role backup_dump inherit;                                         -- so the pg_read_all_data membership below applies
grant pg_read_all_data to backup_dump;                                  -- SELECT on every table and view, USAGE on every schema
alter role backup_dump set default_transaction_read_only = on;          -- every session starts read-only
alter role backup_dump set statement_timeout = 0;                       -- the data dump reads the biggest table in one go

-- ===== Check: read the lines below; every row should say "ok" ====================================================================
select 'reporter: can log in, not a superuser, no bypass'                      as check_name,
       (select rolcanlogin and not rolsuper and not rolbypassrls and not rolcreaterole from pg_roles where rolname = 'backup_reporter') as ok
union all select 'reporter: can run record_backup()',
       has_function_privilege('backup_reporter', 'public.record_backup(boolean,bigint,text)', 'execute')
union all select 'reporter: cannot read the readings',
       not has_table_privilege('backup_reporter', 'public.noise_logs', 'select')
union all select 'reporter: cannot read the login data',
       not has_table_privilege('backup_reporter', 'auth.users', 'select')
union all select 'reporter: cannot create anything in public',
       not has_schema_privilege('backup_reporter', 'public', 'create')
union all select 'dump login: can read the readings and the login data',
       has_table_privilege('backup_dump', 'public.noise_logs', 'select') and has_table_privilege('backup_dump', 'auth.users', 'select')
union all select 'dump login: cannot write or call record_backup()',
       not has_table_privilege('backup_dump', 'public.noise_logs', 'insert')
       and not has_table_privilege('backup_dump', 'public.noise_logs', 'delete')
       and not has_function_privilege('backup_dump', 'public.record_backup(boolean,bigint,text)', 'execute')
union all select 'dump login: cannot create anything in public',
       not has_schema_privilege('backup_dump', 'public', 'create')
union all select 'dump login: sessions are read-only by default, no superuser',
       exists (select 1 from pg_roles where rolname = 'backup_dump' and not rolsuper and not rolcreaterole and rolconfig @> array['default_transaction_read_only=on']);

-- ===== PASSWORDS (do these two by hand, once; do NOT save them in this file or paste them in chat) =============================
-- Make two long random passwords on your PC (letters and digits only, so they need no special handling in a connection string):
--     openssl rand -hex 24          (run it twice)
-- Then, in the SQL editor, one line each (replace the words in capitals), run, and put the same passwords straight into the two
-- GitHub secrets (README, "Smaller keys for the backup"). The editor may keep the query as a snippet: delete it afterwards.
--   alter role backup_dump     with password 'PASTE-FIRST-PASSWORD-HERE';
--   alter role backup_reporter with password 'PASTE-SECOND-PASSWORD-HERE';

-- ===== UNDO (you should not need it) ===========================================================================================
-- drop owned by backup_reporter; drop role if exists backup_reporter;
-- drop owned by backup_dump;     drop role if exists backup_dump;
