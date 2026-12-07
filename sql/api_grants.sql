-- DATA API GRANTS FOR NEW TABLES: grant_api_access() + a read-only check
--
-- Why: from October 30, 2026, Supabase stops automatically letting the API keys reach NEW tables in "public". Existing tables
-- keep their access. A table made after that date (a new migration, a dropped-and-recreated table, or a restore into a new
-- project) gets NO access until it is granted. Without a grant the site and Pis get "permission denied" from that table.
--
-- Who uses what in this project:
--   * service_role (the secret key): the Pi's 311 filer and admin work. It skips RLS, so it should reach every table.
--   * anon (the public/publishable key): the website, and the Pis' device_* RPCs. Those RPCs are security definer, so they
--     do NOT need table grants. Give anon only what the website itself reads or writes directly.
--   * authenticated: not used by this project (no user logins). Nothing is granted to it.
--
-- Paste the WHOLE file into the Supabase SQL editor and run it once. Safe to run again. It changes no table's access by itself.
--   PART 1 makes the helper. It is for YOU, in the SQL editor only: the public key cannot call it.
--   PART 2 is a read-only check: one row per table or view and what each key can do. Run it any time (after a restore, after
--          a new migration) to spot a table nobody can reach, or a public table without row-level security.
--
-- HOW TO USE IT in a new migration, right after "create table":
--     alter table public.my_table enable row level security;            -- before giving the public key anything
--     select public.grant_api_access('public.my_table');                -- private table: only the secret key
--     select public.grant_api_access('public.my_table', '{select}');    -- the site reads it
--     select public.grant_api_access('public.my_table', '{insert}');    -- the site's forms write it (like contacts)
-- Then add the RLS policies that say WHICH rows the public key may see or add, as before. Grants open the door to the table;
-- policies still decide the rows.

-- ===== PART 1: the helper ==================================================================================================
create or replace function public.grant_api_access(
  p_table  regclass,
  p_public text[] default '{}'   -- what the public key may do: any of select, insert, update, delete. Empty = private table.
)
returns text
language plpgsql
set search_path = ''
as $$
declare
  v_schema   text;
  v_kind     char;
  v_rls      boolean;
  v_public   text[];
  v_bad      text[];
  v_colgrant boolean;
  v_seq      regclass;
  v_seqs     int := 0;
begin
  select n.nspname, c.relkind, c.relrowsecurity
    into v_schema, v_kind, v_rls
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where c.oid = p_table;

  if v_schema is distinct from 'public' then
    raise exception 'grant_api_access: % is not in the public schema', p_table;
  end if;
  if v_kind not in ('r', 'p', 'v', 'm') then
    raise exception 'grant_api_access: % is not a table or view', p_table;
  end if;

  select coalesce(array_agg(distinct lower(btrim(x)) order by lower(btrim(x))), '{}')
    into v_public from unnest(coalesce(p_public, '{}')) x;
  select array_agg(x) into v_bad from unnest(v_public) x where x not in ('select', 'insert', 'update', 'delete');
  if v_bad is not null then
    raise exception 'grant_api_access: unknown privilege(s) %. Use select, insert, update or delete.', v_bad;
  end if;

  -- The public key must never get a table without row-level security (views carry their own rules).
  if cardinality(v_public) > 0 and v_kind in ('r', 'p') and not v_rls then
    raise exception 'grant_api_access: turn on row-level security first: alter table % enable row level security;', p_table;
  end if;

  -- A table that hides some columns from the public key (like stations.address) must stay hand-granted, column by column.
  select exists (select 1 from pg_attribute a
                  where a.attrelid = p_table and a.attnum > 0 and not a.attisdropped and a.attacl is not null)
    into v_colgrant;
  if 'select' = any(v_public) and v_colgrant then
    raise exception 'grant_api_access: % uses column-level grants; grant its public columns by hand so private ones stay hidden', p_table;
  end if;

  -- The secret key reaches everything. (No-op on a view where a privilege does not apply.)
  execute format('grant select, insert, update, delete on %s to service_role', p_table);

  if cardinality(v_public) > 0 then
    execute format('grant %s on %s to anon', array_to_string(v_public, ', '), p_table);
  end if;

  -- Counters behind serial / identity id columns: whoever inserts needs them.
  for v_seq in
    select d.objid::regclass
      from pg_depend d join pg_class s on s.oid = d.objid and s.relkind = 'S'
     where d.refobjid = p_table and d.classid = 'pg_class'::regclass and d.deptype in ('a', 'i')
  loop
    execute format('grant usage, select on sequence %s to service_role', v_seq);
    if 'insert' = any(v_public) then
      execute format('grant usage on sequence %s to anon', v_seq);
    end if;
    v_seqs := v_seqs + 1;
  end loop;

  return format('%s: secret key = select, insert, update, delete; public key = %s%s',
                p_table,
                case when cardinality(v_public) = 0 then 'none' else array_to_string(v_public, ', ') end,
                case when v_seqs > 0 then format(' (+ %s id counter%s)', v_seqs, case when v_seqs > 1 then 's' end) else '' end);
end
$$;

revoke all on function public.grant_api_access(regclass, text[]) from public;
do $r$
begin
  execute 'revoke all on function public.grant_api_access(regclass, text[]) from anon, authenticated';
exception when undefined_object then null;   -- plain Postgres without Supabase's roles (testing)
end
$r$;

-- ===== PART 2: check (read-only) ===========================================================================================
-- status: OK; CHECK = the secret key can't read it (a table made after Oct 30 without grants, or a restore that lost them);
--         RISK = the public key can reach a table that has row-level security OFF.
select c.relname                                                             as table_name,
       case c.relkind when 'v' then 'view' when 'm' then 'view' else 'table' end as kind,
       case when c.relkind in ('r', 'p') then case when c.relrowsecurity then 'on' else 'OFF' end else '-' end as rls,
       concat_ws(', ',
         case when has_table_privilege('anon', c.oid, 'select') then 'select'
              when has_any_column_privilege('anon', c.oid, 'select') then 'select (some columns)' end,
         case when has_table_privilege('anon', c.oid, 'insert') then 'insert'
              when has_any_column_privilege('anon', c.oid, 'insert') then 'insert (some columns)' end,
         case when has_table_privilege('anon', c.oid, 'update') then 'update'
              when has_any_column_privilege('anon', c.oid, 'update') then 'update (some columns)' end,
         case when has_table_privilege('anon', c.oid, 'delete') then 'delete' end)      as public_key,
       concat_ws(', ',
         case when has_table_privilege('service_role', c.oid, 'select') then 'select' end,
         case when has_table_privilege('service_role', c.oid, 'insert') then 'insert' end,
         case when has_table_privilege('service_role', c.oid, 'update') then 'update' end,
         case when has_table_privilege('service_role', c.oid, 'delete') then 'delete' end) as secret_key,
       case
         when not has_table_privilege('service_role', c.oid, 'select')
           then 'CHECK: no grants. Run: select public.grant_api_access(''public.' || c.relname || ''');'
         when c.relkind in ('r', 'p') and not c.relrowsecurity
              and has_any_column_privilege('anon', c.oid, 'select, insert, update')
           then 'RISK: public key can reach a table with RLS off'
         else 'OK'
       end                                                                   as status
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
 where n.nspname = 'public' and c.relkind in ('r', 'p', 'v', 'm')
 order by (case when has_table_privilege('service_role', c.oid, 'select') then 1 else 0 end), c.relname;
