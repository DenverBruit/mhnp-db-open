-- WHAT'S INSTALLED: one check that says, in plain words, which SQL files have been run, which scheduled jobs exist and
-- how their last run went, and whether data is still arriving. Read-only: it looks, it never changes anything.
--
-- HOW TO USE: paste this WHOLE file into the Supabase SQL editor and press Run (once; again whenever this file changes).
-- From then on, any time:
--     select * from public.whats_installed();
-- Read the status column:
--     OK        installed / running / recent
--     NOT RUN   nothing from that file is in the database: run the file
--     PARTLY    some of it is there: run the file again (every file is safe to re-run), then check the "missing" list
--     STALE     installed, but nothing new has arrived for longer than expected: see the runbook, "If something stops"
--     FAILED    a scheduled job's last run failed: the detail column has its error
--     CHECK     worth a look (for example the database nearing the free plan's 500 MB)
--     INFO      for your information (one-time fixes and read-only reports have nothing to install)
-- It replaces migration_check.sql (kept in the folder for its older one-off checks).
--
-- WHEN A NEW SQL FILE IS ADDED: add its tables, columns and functions to the list in PART 1 below, so this check knows it.

create or replace function public.whats_installed()
returns table (section text, item text, status text, detail text)
language plpgsql stable security definer
set search_path = public, pg_temp
as $fn$
declare
  r record;
  missing text[];
  have int;
  total int;
  t timestamptz;
  has_cron boolean := to_regclass('cron.job') is not null;
begin
  -- ===== PART 1: what each SQL file leaves behind, in the order they're normally run =====================================
  -- (Nov 23 2026: summary_cache.sql renamed the full public_summary and rumble_compare to *_compute, so files 26 and 32 check those)
  -- kind: t = table, v = view, f = function, c = column (table.column), g = trigger, i = index, s = view option security_invoker,
  --       h = hidden column (table.column): the public (anon) role cannot read it
  --       w = function/text: that function's code contains the text (catches a later file putting back an older version)
  for r in
    select * from (values
      ( 1, 'device_auth.sql',             array['f:_device_from_token','f:issue_device_token','f:revoke_device_token','f:device_station','f:device_seen','f:device_push_reading','c:devices.token_hash','i:noise_logs_no_copies_idx','c:pending_reports.case_number','w:device_report_finish/p_case_number']),
      ( 2, 'devices_health.sql',          array['c:devices.cpu_temp_c','c:devices.throttled','c:devices.fan_on']),
      ( 3, 'devices_restarts.sql',        array['c:devices.booted_at','c:devices.monitor_started_at','c:devices.last_watchdog_reason','c:devices.sensor_power_cycles']),
      ( 4, 'stations_public.sql',         array['c:stations.sensor_distance_ft','c:stations.status']),
      ( 5, 'stations_host_wanted.sql',    array['c:stations.status']),
      ( 6, 'stations_corridor.sql',       array['c:stations.corridor','c:stations.exact_latitude','c:stations.exact_longitude','f:stations_set_corridor','g:stations_set_corridor']),
      ( 7, 'stations_public_location.sql',array['c:stations.segment','c:stations.report_location']),
      ( 8, 'stations_traffic.sql',        array['c:stations.daily_traffic','c:stations.traffic_source']),
      ( 9, 'add_station.sql',             array['f:save_station','f:_metres_between','f:_is_residential_zone','c:stations.zone_district','f:_monitor_zone_type','c:stations.zone_type','c:stations.residents_1000ft','w:save_station/p_residents_1000ft']),
      (10, 'noise_logs_retention.sql',    array['t:noise_hourly','c:noise_hourly.delta_hist','c:noise_hourly.delta_hist_clean','f:rollup_noise_hourly','f:prune_noise_logs','f:station_delta_baseline','f:backfill_hist_without_events','w:rollup_noise_hourly/noise_minute']),
      (11, 'edge_snapshot.sql',           array['f:public_snapshot','f:public_summary','i:noise_logs_events_ts_idx']),
      (12, 'report_stats_security.sql',   array['v:report_stats','s:report_stats']),
      (13, 'form_guards.sql',             array['f:contacts_guard','f:pending_reports_guard','g:contacts_guard','g:pending_reports_guard','c:contacts.created_at','w:pending_reports_guard/10 failed tries']),
      (14, 'host_agreements.sql',         array['t:host_agreements','c:host_agreements.wifi_reach','c:host_agreements.shaded','c:host_agreements.camera','f:host_agreements_guard','f:check_new_hosts','g:host_agreements_guard']),
      (15, 'contacts_stories.sql',        array['c:contacts.story','c:contacts.story_share_ok']),
      (16, 'report_alerts.sql',           array['f:check_report_alerts','c:pending_reports.alerted_status']),
      (17, 'temp_alerts.sql',             array['f:check_temp_alerts','c:alert_settings.temp_warn_c','c:devices.temp_alert_state']),
      (18, 'alerts_heartbeat.sql',        array['f:check_alerts_and_ping','c:alert_settings.heartbeat_url']),
      (20, 'event_baseline.sql',          array['c:noise_logs.base_dba','c:noise_logs.base_dbc']),
      (21, 'research_data.sql',           array['t:noise_minute','f:device_push_minutes','f:research_hourly','f:research_daily','c:noise_logs.duration_s','c:noise_logs.lae']),
      (22, 'weather_flags.sql',           array['t:weather_hourly','v:weather_flags','f:weather_collect','f:weather_backfill']),
      (23, 'rumble_compare.sql',          array['f:rumble_compare']),
      (24, 'api_grants.sql',              array['f:grant_api_access']),
      (25, 'passes.sql',                  array['t:noise_passes','c:noise_passes.dba_at_max_dbc','f:device_push_passes','v:research_passes','f:pass_counts','f:unmatched_events']),
      (26, 'weather_counts.sql',          array['f:in_weather_set_aside','w:public_snapshot/in_weather_set_aside','w:rumble_compare_compute/in_weather_set_aside']),
      (27, 'weather_15min.sql',           array['t:weather_15min','t:weather_acoustic','f:weather_slot_reason','f:weather_set_aside_slots','f:weather_acoustic_fill','f:weather_backfill_15min','w:weather_collect/minutely_15']),
      (28, 'distance_norm.sql',           array['f:distance_adjust_db','v:research_passes_normalized']),
      (29, 'peak_share.sql',              array['f:peak_energy_share']),
      (30, 'night_reach.sql',             array['f:night_loud_level','f:night_loud_level_dbc']),
      (31, 'data_alerts.sql',             array['t:data_alert_state','f:check_data_alerts','w:check_alerts_and_ping/check_data_alerts']),
      (32, 'speedup.sql',                 array['t:weather_aside','t:peak_share_cache','f:weather_aside_refresh','f:peak_share_refresh','f:speedup_refresh','f:peak_energy_share_compute','w:in_weather_set_aside/weather_aside','w:check_data_alerts/peak_share_cache','w:public_summary_compute/weather_aside','w:audio_group_counts/weather_aside']),
      (33, 'burst_facts.sql',             array['f:burst_facts']),
      (34, 'calibration.sql',             array['t:meter_calibrations','v:calibration_status','f:add_calibration','f:activate_calibration','f:clear_calibration','f:station_checks','f:calibration_history','c:devices.cal_source','c:devices.sensor_uid','w:device_station/meter_calibrations','w:device_seen/cal_source']),
      (35, 'report_filer.sql',            array['c:devices.role','c:pending_reports.claimed_by','f:device_report_context','f:issue_filer_token','w:device_pending_reports/_device_may_file','w:device_report_step/claimed_by','w:device_reports_recover/claimed_by','w:device_report_finish/claimed_by']),
      (36, 'loud_level_50ft.sql',         array['f:loud_level_50ft']),
      (37, 'filer_alerts.sql',            array['f:check_filer_alerts','w:check_alerts_and_ping/check_filer_alerts']),
      (38, 'wifi_signal.sql',             array['c:devices.wifi_signal_dbm','c:devices.wifi_signal_min_dbm','w:device_seen/wifi_signal_dbm']),
      (39, 'dbz.sql',                     array['c:noise_minute.lzeq','c:noise_passes.max_dbz','w:device_push_minutes/lzeq','w:device_push_passes/max_dbz']),
      (40, 'quiet_pi_alerts.sql',        array['t:alert_settings','t:alert_state','f:send_alert','f:check_alerts','f:mute_alert','f:fmt_age','c:alert_settings.token','c:alert_settings.last_error']),
      (41, 'new_contact_alert.sql',      array['f:check_new_contacts','c:alert_settings.contacts_seen_at']),
      (42, 'admin_health.sql',           array['t:maintenance_log','f:admin_health','t:db_size_snapshots','f:take_db_snapshot','t:backup_status','f:record_backup','w:admin_health/db_size_snapshots','w:admin_health/backup_status']),
      (43, 'saved_from_live.sql',        array['t:admins','f:is_admin','f:events_by_hour','f:wind_background_check','w:is_admin/aal2']),
      (44, 'stations_road_owner.sql',    array['c:stations.road_owner']),
      (45, 'research_set_asides.sql',    array['f:research_set_aside_minutes','w:research_hourly/research_set_aside_minutes','w:research_daily/research_set_aside_minutes','w:burst_facts/research_set_aside_minutes']),
      (46, 'burst_cache.sql',            array['t:burst_hourly_cache','t:burst_facts_cache','f:burst_cache_refresh','t:burst_night_cache','c:burst_hourly_cache.lamax','c:burst_night_cache.kind']),
      (47, 'summary_cache.sql',          array['t:summary_cache','f:summary_cache_refresh','f:public_summary_compute','f:rumble_compare_compute','w:public_summary/summary_cache','w:rumble_compare/summary_cache']),
      (48, 'noise_daily.sql',            array['t:noise_daily','f:refresh_noise_daily','c:noise_daily.events_set_aside','w:refresh_noise_daily/weather_aside','c:noise_daily.ldn_dba','c:noise_daily.events_lf','c:noise_daily.rumbles_by_hour','c:noise_daily.daily_traffic','w:refresh_noise_daily/ldn_dba']),
      (49, 'devices_sensor_status.sql',  array['c:devices.sensor_ok','c:devices.sensor_bad_since','c:devices.sensor_last_fail','c:devices.sensor_last_bad_to','w:device_seen/sensor_last_fail']),
      (50, 'retire_meter.sql',            array['f:retire_meter']),
      (51, 'backup_alerts.sql',           array['f:check_backup_alerts','w:check_alerts_and_ping/check_backup_alerts']),
      (52, 'label_privacy.sql',        array['w:device_push_reading/sound labels are no longer stored','w:device_push_reading/lae','h:noise_logs.audio_group','h:noise_logs.audio_labels']),
      (53, 'monthly_stats.sql',          array['t:monthly_stats','f:refresh_monthly_stats','c:monthly_stats.night_ge70']),
      (54, 'oct_bands.sql',              array['c:noise_passes.bands_at_max_dba','c:noise_passes.bands_at_max_dbc','f:_clean_bands','w:device_push_passes/bands_at_max_dbc']),
      (55, 'night_baseline.sql',         array['t:night_baseline','t:night_baseline_state','t:night_baseline_accepts','f:refresh_night_baseline','f:night_baseline_report','f:check_night_baseline_alerts','f:update_night_baseline_state','f:accept_night_baseline','f:night_baseline_daily','w:admin_health/night_baseline_report']),
      (56, 'oct_band_view.sql',          array['v:noise_pass_bands','s:noise_pass_bands']),
      (57, 'oct_band_series.sql',        array['t:noise_pass_series','f:_clean_series','w:device_push_passes/_clean_series','v:noise_pass_series_bands','s:noise_pass_series_bands']),
      (58, 'devices_sensor_model.sql',    array['c:devices.sensor_model','c:devices.bands_mode','w:device_seen/bands_mode']),
      (59, 'oct_band_shapes.sql',         array['f:band_shapes']),
      (60, 'pass_pulse.sql',              array['c:noise_passes.pulse_hz','c:noise_passes.pulse_db','c:noise_passes.pulse_share','c:noise_passes.pulse_s','c:noise_passes.pulse_spec','f:_clean_pulse_spec','w:device_push_passes/pulse_spec']),
      (61, 'pass_pulse_peak.sql',         array['c:noise_passes.pulse_peak','f:_clean_pulse_peak','w:device_push_passes/pulse_peak']),
      (62, 'bench_weather.sql',           array['f:weather_slot_reason']),
      (63, 'pass_sound_score.sql',        array['f:pass_sound_score']),
      (64, 'meter_test_times.sql',        array['f:meter_test_slot','w:weather_slot_reason/meter_test_slot']),
      (65, 'device_history.sql',          array['t:device_history','c:devices.code_version','f:_record_device_history','w:device_seen/code_version']),
      (66, 'heard_rain_restart.sql',      array['w:weather_acoustic_fill/2027-01-01'])
    ) as x(ord, file, objs)
    order by ord
  loop
    missing := '{}'; have := 0; total := array_length(r.objs, 1);
    for i in 1 .. total loop
      declare k text := split_part(r.objs[i], ':', 1); n text := split_part(r.objs[i], ':', 2); ok boolean;
      begin
        ok := case k
          when 't' then to_regclass('public.' || n) is not null
          when 'v' then to_regclass('public.' || n) is not null
          when 'i' then to_regclass('public.' || n) is not null
          when 'f' then exists (select 1 from pg_proc p join pg_namespace s on s.oid = p.pronamespace where s.nspname = 'public' and p.proname = n)
          when 'c' then exists (select 1 from information_schema.columns where table_schema = 'public'
                                and table_name = split_part(n, '.', 1) and column_name = split_part(n, '.', 2))
          when 'g' then exists (select 1 from pg_trigger where tgname = n and not tgisinternal)
          when 'h' then not has_column_privilege('anon', 'public.' || split_part(n, '.', 1), split_part(n, '.', 2), 'select')
          when 's' then exists (select 1 from pg_class c join pg_namespace s on s.oid = c.relnamespace
                                where s.nspname = 'public' and c.relname = n and 'security_invoker=true' = any (coalesce(c.reloptions, '{}')))
          when 'w' then exists (select 1 from pg_proc p join pg_namespace s on s.oid = p.pronamespace
                                where s.nspname = 'public' and p.proname = split_part(n, '/', 1)
                                  and strpos(p.prosrc, split_part(n, '/', 2)) > 0)
        end;
        if ok then have := have + 1; else missing := missing || r.objs[i]; end if;
      end;
    end loop;
    section := '1 SQL files'; item := lpad(r.ord::text, 2, '0') || ' ' || r.file;
    status := case when have = total then 'OK' when have = 0 then 'NOT RUN' else 'PARTLY' end;
    detail := case when have = total then 'all ' || total || ' parts present'
                   else 'missing: ' || array_to_string(array(
                          select case split_part(m, ':', 1) when 't' then 'table ' when 'v' then 'view ' when 'f' then 'function '
                                      when 'c' then 'column ' when 'g' then 'trigger ' when 'i' then 'index '
                                      when 's' then 'security setting on ' when 'h' then 'public access still open to ' when 'w' then 'latest version of ' end
                                 || split_part(split_part(m, ':', 2), '/', 1)
                          from unnest(missing) m), ', ') end;
    return next;
  end loop;

  -- one-time fixes and read-only reports: nothing to install; where a fix leaves a trace, say whether it is there
  section := '1 SQL files';
  item := '-- audio_relabel.sql (one-time fix)'; status := 'INFO';
  detail := case when exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'noise_logs' and column_name = 'audio_group_v1')
                 then 'ran (backup column audio_group_v1 exists)' else 'no backup column audio_group_v1: not run, or run before backups were added' end;
  return next;
  item := '-- audio_group_merge.sql (one-time fix)'; status := 'INFO';
  select count(*) into have from public.noise_logs where audio_group = 'vehicle';
  detail := case when have = 0 then 'done: no events still labelled ''vehicle''' else have || ' events still labelled ''vehicle'': run it' end;
  if have > 0 then status := 'NOT RUN'; end if;
  return next;
  item := '-- audio_corridor.sql (one-time fix)'; status := 'INFO';
  detail := case when exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'noise_logs' and column_name = 'audio_group_v3')
                 then 'ran (backup column audio_group_v3 exists)' else 'no backup column audio_group_v3: optional, only for events logged before Oct 12 2026' end;
  return next;
  item := '-- reapply_current_rule.sql (one-time fix)'; status := 'INFO';
  detail := case when to_regclass('public.noise_logs_rule_backup') is not null then 'ran (backup tables exist)' else 'not run (only needed after a rule change)' end;
  return next;
  item := '-- tidy_permissions.sql (one-time tidy-up, Oct 30 2026)'; status := 'INFO';
  detail := case when to_regprocedure('public.get_311_counts_by_station()') is null then 'ran (unused functions and dead rules removed)' else 'not run' end;
  return next;
  item := '-- tighten_cache_grants.sql (one-time tidy-up, Dec 1 2026)'; status := 'INFO';
  detail := case when has_table_privilege('anon', 'public.summary_cache', 'insert') then 'not run (the cache tables still let the public key write; row-level security blocks it, but run the file)' else 'ran (cache tables are read-only for the public key)' end;
  return next;
  item := '-- backup_logins.sql (two small logins for the nightly backup, Dec 2 2026)'; status := 'INFO';
  detail := case when exists (select 1 from pg_roles where rolname = 'backup_reporter') and exists (select 1 from pg_roles where rolname = 'backup_dump') then 'ran (backup_dump and backup_reporter exist; since Dec 3 2026 the nightly backup uses them; the GitHub secrets SUPABASE_DUMP_DB_URL and SUPABASE_REPORT_DB_URL hold their logins)' else 'not run (the nightly backup needs these two logins: run sql/backup_logins.sql)' end;
  return next;
  item := '-- audio_samples.sql (optional: the table for the monitor''s AUDIO_CAPTURE setting)'; status := 'INFO';
  detail := case when to_regclass('public.audio_samples') is null then 'not installed (the capture setting is off; the table was removed Dec 6 2026 by remove_unused.sql)' else 'installed (a monitor with AUDIO_CAPTURE=1 can save numbers into it)' end;
  return next;
  item := '-- remove_unused.sql (one-time tidy-up, Dec 6 2026)'; status := 'INFO';
  detail := case when to_regclass('public.noise_hourly_delta_hist_backup_nov15') is null then 'ran (the Nov 15 backup table is gone)' else 'not run (the Nov 15 backup table is still there; nothing uses it)' end;
  return next;
  item := '-- reindex_noise_logs.sql (rebuilds the noise_logs indexes after the nightly trim; Dec 27 2026)';
  status := case when pg_indexes_size('public.noise_logs') > 40 * 1048576 and pg_indexes_size('public.noise_logs') > 3 * pg_relation_size('public.noise_logs') then 'CHECK' else 'INFO' end;
  detail := 'noise_logs: indexes ' || (pg_indexes_size('public.noise_logs') / 1048576) || ' MB, data ' || (pg_relation_size('public.noise_logs') / 1048576) || ' MB'
            || case when status = 'CHECK' then ' - the indexes have swollen: run sql/reindex_noise_logs.sql again' else ' (a healthy table has indexes about the size of its data or less)' end
            || case when pg_get_functiondef('public.prune_noise_logs(integer, integer, real)'::regprocedure) ilike '%reindex table public.noise_logs%'
                    then '; the nightly trim rebuilds them' else '; the nightly trim does not rebuild them yet: paste sql/noise_logs_retention.sql' end;
  return next;
  item := '-- scheduled_jobs.sql (all pg_cron jobs, for a restore)'; status := 'INFO';
  have := 0;
  if has_cron then execute 'select count(*) from cron.job' into have; end if;
  detail := case when not has_cron then 'pg_cron is off: turn it on, then run the file' when have >= 13 then 'the 13 jobs are scheduled (section 2 shows each one)' else 'fewer than 13 jobs are scheduled: after a restore, run the file' end;
  return next;
  item := '-- war_zone_comparison.sql, migration_check.sql, supabase.sql'; status := 'INFO';
  detail := 'read-only reports or a one-off device row: nothing to install';
  return next;
  item := '-- bench_station.sql (the hidden bench-zero station)'; status := 'INFO';
  detail := case when exists (select 1 from public.stations where id = 'bench-zero') then 'bench-zero exists' else 'not run (only needed to test a new meter)' end;
  return next;

  -- ===== PART 2: scheduled jobs (pg_cron) ===============================================================================
  if not has_cron then
    section := '2 Scheduled jobs'; item := 'pg_cron'; status := 'NOT RUN'; detail := 'the pg_cron extension is off: no scheduled job can run';
    return next;
  else
    for r in
      select * from (values
        ('noise-rollup',    'noise_logs_retention.sql', 'summarizes each hour into noise_hourly'),
        ('noise-prune',     'noise_logs_retention.sql', 'deletes routine readings older than 72 h'),
        ('quiet-pi-alerts', 'alerts_heartbeat.sql',     'Telegram alert when a monitor goes quiet; pings the heartbeat'),
        ('new-contact-alert','new_contact_alert.sql',   'Telegram alert for a new contact-form message'),
        ('new-host-alert',  'host_agreements.sql',      'Telegram alert for a new host sign-up'),
        ('weather-collect', 'weather_flags.sql',        'fetches hourly wind and rain for each monitor'),
        ('weather-aside',   'speedup.sql',              'remembers which 15-minute slots are set aside for weather; refreshes peak share'),
        ('burst-cache',     'burst_cache.sql',          'works out the bursts chart''s hourly numbers for Noise at Night'),
        ('summary-cache',   'summary_cache.sql',        'keeps the site-wide 14-day totals and the rumble comparison ready, every 10 minutes'),
        ('noise-daily',     'noise_daily.sql',          'adds up each day into noise_daily for the meter panel''s long-term view, every hour'),
        ('db-snapshot',     'admin_health.sql',         'records the database''s size once a day, so the System health tab can say how fast it grows'),
        ('monthly-stats',   'monthly_stats.sql',        'works out last month''s figures for Key Findings, in the first week of each month'),
        ('night-baseline',  'night_baseline.sql',       'records each monitor''s quiet 1-4 AM level once a day and sends a Telegram alert if it has shifted')
      ) as x(job, file, what)
    loop
      section := '2 Scheduled jobs'; item := r.job || ' (' || r.file || ')';
      declare active boolean; last_status text; last_end timestamptz; last_msg text; n int;
      begin
        execute 'select count(*), bool_or(active) from cron.job where jobname = $1' into n, active using r.job;
        if n = 0 then
          status := 'NOT RUN'; detail := 'no such job: schedule it (see the file''s STEPS) - ' || r.what;
        elsif not active then
          status := 'NOT RUN'; detail := 'the job exists but is switched off - ' || r.what;
        else
          if to_regclass('cron.job_run_details') is not null then
            execute 'select d.status, d.end_time, left(coalesce(d.return_message, ''''), 160) from cron.job_run_details d
                     join cron.job j on j.jobid = d.jobid where j.jobname = $1 order by d.start_time desc limit 1'
              into last_status, last_end, last_msg using r.job;
          end if;
          if last_status is null then
            status := 'OK'; detail := 'scheduled; no run recorded yet - ' || r.what;
          elsif last_status = 'failed' then
            status := 'FAILED'; detail := 'last run ' || to_char(last_end at time zone 'America/Denver', 'Mon DD HH24:MI') || ' Denver: ' || last_msg;
          else
            status := 'OK'; detail := 'last run ' || coalesce(to_char(last_end at time zone 'America/Denver', 'Mon DD HH24:MI') || ' Denver', 'in progress') || ' - ' || r.what;
          end if;
        end if;
      end;
      return next;
    end loop;
  end if;

  -- ===== PART 3: is data still arriving? ================================================================================
  -- each active monitor: its newest reading (routine readings arrive every 15 s, so more than 15 minutes = stale)
  for r in select s.id from public.stations s where s.is_active is true and coalesce(s.status, 'active') <> 'recruiting' order by s.id loop
    section := '3 Data arriving'; item := 'readings from ' || r.id;
    select max(l."timestamp") into t from public.noise_logs l where l.station_id = r.id;
    status := case when t is null then 'STALE' when t > now() - interval '15 minutes' then 'OK' else 'STALE' end;
    detail := case when t is null then 'no readings at all' else 'newest ' || to_char(t at time zone 'America/Denver', 'Mon DD HH24:MI') || ' Denver ('
              || case when now() - t < interval '1 hour' then round(extract(epoch from now() - t) / 60) || ' min ago'
                      else round(extract(epoch from now() - t) / 3600, 1) || ' h ago' end || ')' end;
    return next;
  end loop;

  -- the other data, each with how fresh it should be
  for r in
    select * from (values
      ('minute summaries',  'noise_minute',   'minute_start', interval '20 minutes', 'uploaded every 5 min'),
      ('vehicle passes',    'noise_passes',   'start_at',     interval '2 hours',    'uploaded every 5 min, whenever a loud pass happens'),
      ('hourly summaries',  'noise_hourly',   'hour_start',   interval '3 hours',    'written by the noise-rollup job'),
      ('weather',           'weather_hourly', 'hour_start',   interval '4 hours',    'written by the weather-collect job'),
      ('15-minute rain',    'weather_15min',  'slot_start',   interval '4 hours',    'written by the weather-collect job (weather_15min.sql)'),
      ('rain heard',        'weather_acoustic','slot_start',  interval '4 hours',    'worked out by the weather-collect job from the minute summaries'),
      ('weather set-asides','peak_share_cache','computed_at', interval '3 hours',    'refreshed every hour by the weather-aside job (speedup.sql)'),
      ('bursts chart',      'burst_hourly_cache','computed_at', interval '3 hours',  'refreshed every hour by the burst-cache job (burst_cache.sql); older than 3 h and the page falls back to the slow query'),
      ('site totals',       'summary_cache',     'computed_at', interval '1 hour',   'refreshed every 10 minutes by the summary-cache job (summary_cache.sql); older than 30 min and the site works the totals out on the spot again'),
      ('daily summaries',   'noise_daily',       'updated_at',  interval '3 hours',  'refreshed every hour by the noise-daily job (noise_daily.sql); the meter panel''s long-term view reads it')
    ) as x(what, tbl, col, fresh, how)
  loop
    section := '3 Data arriving'; item := r.what;
    if to_regclass('public.' || r.tbl) is null then
      status := 'NOT RUN'; detail := 'no ' || r.tbl || ' table yet';
    else
      execute format('select max(%I) from public.%I', r.col, r.tbl) into t;
      status := case when t is null then 'STALE' when t > now() - r.fresh then 'OK' else 'STALE' end;
      detail := case when t is null then 'empty - ' || r.how
                     else 'newest ' || to_char(t at time zone 'America/Denver', 'Mon DD HH24:MI') || ' Denver - ' || r.how end;
    end if;
    return next;
  end loop;

  -- Pis checking in (devices.last_seen, every 5 min)
  if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'devices' and column_name = 'last_seen') then
    -- the meters, and the 311 filer Pi (report_filer.sql: it has no station)
    for r in execute 'select hardware_serial, station_id, last_seen from public.devices d
                       where station_id is not null or to_jsonb(d) ->> ''role'' = ''filer'' order by station_id nulls last' loop
      section := '3 Data arriving'; item := 'Pi ' || coalesce(r.station_id, '311 filer') || ' checking in';
      status := case when r.last_seen is null then 'STALE' when r.last_seen > now() - interval '20 minutes' then 'OK' else 'STALE' end;
      detail := case when r.last_seen is null then 'never' else 'last seen ' || to_char(r.last_seen at time zone 'America/Denver', 'Mon DD HH24:MI') || ' Denver' end;
      return next;
    end loop;
  end if;

  -- database size against the free plan's 500 MB
  section := '4 Database'; item := 'size';
  have := (pg_database_size(current_database()) / 1048576)::int;
  status := case when have < 400 then 'OK' else 'CHECK' end;
  detail := have || ' MB of the free plan''s 500 MB (Pro: 8 GB)' || case when have >= 400 then ' - time to upgrade or trim noise_minute' else '' end;
  return next;
end
$fn$;
revoke all on function public.whats_installed() from public, anon, authenticated;

-- Run it now:
select * from public.whats_installed();
