do $$ begin if not exists (select 1 from pg_roles where rolname='anon') then create role anon nologin; create role authenticated nologin; create role service_role nologin bypassrls;
create role authenticator login noinherit; grant anon, authenticated, service_role to authenticator; end if; end $$;
grant usage on schema public to anon, authenticated, service_role;
create table stations (id text primary key, name text, address text, sensor_distance_ft real, report_location text);
create table devices (hardware_serial text primary key, station_id text references stations(id), last_seen timestamptz);
create table noise_logs (id bigint generated always as identity primary key, station_id text, "timestamp" timestamptz not null default now(),
  dba real, dbc real, is_siren boolean default false, is_exceedance boolean generated always as (dba >= 85) stored);
create table pending_reports (id bigint generated always as identity primary key, station_id text, status text default 'pending',
  created_at timestamptz default now(), processed_at timestamptz, message text);
create table audio_samples (id bigint generated always as identity primary key, created_at timestamptz not null default now(), station_id text not null,
  event_ts timestamptz not null, dba real, dbc real, event_class text, feature_kind text not null check (feature_kind in ('embedding','scores')),
  feature_dim integer not null, features jsonb not null, bands_db jsonb, rms_dbfs real, peak real, clip_frac real, audio_group text, peak_scores jsonb);
alter table noise_logs enable row level security; alter table devices enable row level security; alter table stations enable row level security;
alter table pending_reports enable row level security; alter table audio_samples enable row level security;
grant select on noise_logs, stations to anon; create policy r on noise_logs for select to anon using (true);
grant insert on pending_reports to anon; create policy i on pending_reports for insert to anon with check (true);
grant all on all tables in schema public to service_role;
insert into stations values ('meter-01','Federal','1234 Federal Blvd',50,null),('meter-02','Colfax','W Colfax',null,null);
insert into devices values ('SER1','meter-01',null),('SER2',null,null);
insert into noise_logs (station_id,"timestamp",dba,dbc) values ('meter-01','2026-10-01 01:00:00+00',90,95);
alter table noise_logs add column event_class text;
insert into noise_logs (station_id,"timestamp",dba,dbc,event_class) values
 ('meter-01','2026-10-02 01:00:00.250+00',91,96,'A'),('meter-01','2026-10-02 01:00:00.250+00',91,96,'A'),('meter-01','2026-10-02 01:00:00.250+00',91,96,'A'),
 ('meter-01','2026-10-02 01:00:00.250+00',60,70,null),   -- same time, different reading: must survive
 ('meter-02','2026-10-02 01:00:00.250+00',91,96,'A');    -- other station: must survive
insert into pending_reports (station_id) values ('meter-01'),('meter-02');
