-- =====================================================================================
-- QCU Room Availability & Request System — 04_security_and_jobs.sql
-- The application connects as qcu_app. It can READ everything it needs but can WRITE only
-- through the SECURITY DEFINER functions, so every rule above is unavoidable.
-- The backend must pass the authenticated user's id as p_requester / p_approver / p_actor.
-- For direct browser calls via Supabase PostgREST, apply supabase/migration.sql instead,
-- which binds every RPC to auth.uid() and enables RLS on every table.
-- =====================================================================================
set search_path = qcu, extensions, public;

do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'qcu_app')       then create role qcu_app nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'qcu_registrar') then create role qcu_registrar nologin; end if;
end $$;

-- Enforce production-safe default: time travel disabled.
update qcu.qcu_settings set value = 'false' where key = 'allow_time_travel';

revoke all on schema qcu from public;
revoke all on all tables    in schema qcu from public;
revoke all on all sequences in schema qcu from public;
revoke all on all functions in schema qcu from public;
alter default privileges in schema qcu revoke all on tables    from public;
alter default privileges in schema qcu revoke all on sequences from public;
alter default privileges in schema qcu revoke all on functions from public;

grant usage on schema qcu to qcu_app, qcu_registrar;

-- Read access (the audit log is readable; writes happen only via triggers; _internal_guard is never granted).
grant select on campuses, buildings, colleges, departments, rooms, academic_terms,
                recurring_class_schedules, schedule_exceptions, room_bookings_and_requests,
                approval_audit_logs, qcu_settings to qcu_app;
grant select (id, employee_no, full_name, role, department_id, college_id, campus_id, is_active) on users to qcu_app;

-- Write paths + housekeeping (for backend-scheduled cron when pg_cron is not installed).
grant execute on function
  get_qcu_room_statuses(timestamptz, timestamptz, uuid, uuid, int, text[], room_type, int, boolean),
  submit_room_request(uuid, uuid, timestamptz, timestamptz, request_purpose, text, int, text[], boolean, text),
  approve_room_request(uuid, uuid, text),
  reject_room_request(uuid, uuid, text),
  cancel_room_request(uuid, uuid, text),
  check_in_reservation(uuid, uuid),
  reassign_room_request(uuid, uuid, uuid, text),
  schedule_maintenance(uuid, timestamptz, timestamptz, text, uuid),
  get_approval_queue(uuid),
  run_housekeeping()
to qcu_app;

-- The registrar/MIS import job maintains the master schedule and one-day exceptions.
grant select, insert, update on recurring_class_schedules, schedule_exceptions to qcu_registrar;
grant select on campuses, buildings, rooms, users, academic_terms, schedule_import_issues to qcu_registrar;
grant execute on function sync_class_sessions(date, date, uuid, uuid) to qcu_registrar;

-- Housekeeping every minute, if pg_cron is installed. Correctness never depends on it.
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('qcu-housekeeping', '* * * * *', 'select * from qcu.run_housekeeping()');
  else
    raise notice 'pg_cron not installed: schedule "select * from qcu.run_housekeeping()" every minute from your backend.';
  end if;
end $$;
