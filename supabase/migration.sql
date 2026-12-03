-- =====================================================================================
-- QCU Room Availability & Request System — supabase/migration.sql
-- Target: Supabase (PostgreSQL 15/16+, PostgREST, GoTrue auth.users, pg_cron).
--
-- Apply AFTER 01_schema.sql, 02_logic.sql, 03_availability.sql (and optionally
-- data/01_new_academic_building.sql). Do NOT rely on 04_security_and_jobs.sql alone
-- when calling from the browser: the base qcu.* functions accept p_requester /
-- p_approver_id / p_actor_id as parameters, which a browser client could forge.
--
-- What this migration does:
--   1. Links qcu.users.auth_user_id -> auth.users(id) with verified-email auto-linking.
--   2. Resolves the caller exclusively from auth.uid() via qcu.qcu_current_user_id().
--   3. Forces allow_time_travel = 'false' and locks down internal tables.
--   4. Enables Row Level Security (RLS) on every qcu.* table with least-privilege
--      SELECT policies for `authenticated` and zero access for `anon`.
--   5. Revokes EXECUTE on raw p_actor-parameterised qcu.* functions from `anon` and
--      `authenticated` (keeping them callable only by `service_role` / `postgres`).
--   6. Exposes auth.uid()-bound RPC wrappers in `public` (PostgREST's default exposed
--      schema) so `supabase.rpc(...)` works with zero impersonation surface.
--
-- Supabase deployment notes:
--   • Enable `btree_gist` in the `extensions` schema before running 01_schema.sql:
--       create extension if not exists btree_gist with schema extensions;
--   • Enable `pg_cron` from the Supabase Dashboard (Database → Extensions) to run
--     qcu.run_housekeeping() every minute as `postgres`.
--   • Do NOT expose the `qcu` schema in PostgREST if you only want clients calling the
--     `public.*` RPCs below; if you also query `qcu` tables directly via PostgREST,
--     add `qcu` to Project Settings → API → Exposed Schemas (RLS below protects them).
--   • PostgREST surfaces custom SQLSTATE codes (QC403/QC404/QC409/QC422/QC429) in
--     `error.code` (with HTTP 400 by default) and the stable token in `error.message`.
-- =====================================================================================

-- 1. Enforce production clock (never allow client time travel in Supabase).
update qcu.qcu_settings set value = 'false' where key = 'allow_time_travel';

-- 2. Link qcu.users to Supabase auth.users.
alter table qcu.users
  add column if not exists auth_user_id uuid unique references auth.users(id) on delete set null;

create unique index if not exists users_auth_user_uq
  on qcu.users (auth_user_id) where auth_user_id is not null and deleted_at is null;

-- Optional auto-link on verified signup / email confirmation: matches pre-provisioned
-- qcu.users rows by lowercase email once GoTrue has verified the email address.
create or replace function qcu.trg_link_auth_user() returns trigger
language plpgsql security definer set search_path = qcu, pg_temp as $$
begin
  if NEW.email is not null and NEW.email_confirmed_at is not null then
    update qcu.users
       set auth_user_id = NEW.id
     where lower(email) = lower(NEW.email)
       and auth_user_id is null
       and deleted_at is null
       and is_active;
  end if;
  return NEW;
end $$;

drop trigger if exists qcu_link_auth_user on auth.users;
create trigger qcu_link_auth_user
  after insert or update of email, email_confirmed_at on auth.users
  for each row execute function qcu.trg_link_auth_user();

-- 3. Resolve authenticated Supabase caller -> qcu.users.id.
-- Non-throwing variant for RLS predicates (returns NULL if unauthenticated/unlinked/inactive).
create or replace function qcu.qcu_try_current_user_id() returns uuid
language sql stable security definer set search_path = qcu, pg_temp as $$
  select u.id
    from qcu.users u
   where u.auth_user_id = auth.uid()
     and u.is_active
     and u.deleted_at is null
   limit 1
$$;

-- Throwing variant for write RPCs.
create or replace function qcu.qcu_current_user_id() returns uuid
language plpgsql stable security definer set search_path = qcu, pg_temp as $$
declare v_uid uuid;
begin
  v_uid := qcu.qcu_try_current_user_id();
  if v_uid is null then
    perform qcu.qcu_raise('QC403', 'NOT_AUTHENTICATED',
      'Signed-in account is not linked to an active QCU user profile.');
  end if;
  return v_uid;
end $$;

-- RLS helper bound to auth.uid() so authenticated users cannot probe other users' approval rights.
create or replace function qcu.qcu_can_current_user_approve(b qcu.room_bookings_and_requests) returns boolean
language sql stable security definer set search_path = qcu, pg_temp as $$
  select coalesce(qcu.qcu_can_approve(qcu.qcu_try_current_user_id(), b), false)
$$;

-- 4. Lock down privileges on qcu schema for Supabase roles (anon, authenticated, service_role).
revoke all on schema qcu from public, anon, authenticated;
revoke all on all tables    in schema qcu from public, anon, authenticated;
revoke all on all sequences in schema qcu from public, anon, authenticated;
revoke all on all functions in schema qcu from public, anon, authenticated;

-- Authenticated users get schema USAGE and SELECT only on RLS-protected tables; zero direct DML.
grant usage on schema qcu to authenticated, service_role;

grant select on
  qcu.campuses,
  qcu.buildings,
  qcu.colleges,
  qcu.departments,
  qcu.rooms,
  qcu.academic_terms,
  qcu.recurring_class_schedules,
  qcu.schedule_exceptions,
  qcu.room_bookings_and_requests,
  qcu.approval_audit_logs,
  qcu.schedule_import_issues
to authenticated;

-- Restrict user directory columns so email / employee_no / auth_user_id are not exposed cross-user.
grant select (id, full_name, role, department_id, college_id, campus_id, is_active)
  on qcu.users to authenticated;

-- Grant EXECUTE ONLY on read-only RLS helpers bound to auth.uid().
grant execute on function
  qcu.qcu_try_current_user_id(),
  qcu.qcu_can_current_user_approve(qcu.room_bookings_and_requests)
to authenticated;

-- Service role (server-side backend, Edge Functions, Registrar MIS sync, cron) gets operational privileges.
grant select, insert, update on
  qcu.campuses, qcu.buildings, qcu.colleges, qcu.departments, qcu.users, qcu.rooms,
  qcu.academic_terms, qcu.recurring_class_schedules, qcu.schedule_exceptions,
  qcu.schedule_import_issues, qcu.qcu_settings
to service_role;
grant select on qcu.room_bookings_and_requests, qcu.approval_audit_logs to service_role;
grant execute on all functions in schema qcu to service_role;
revoke execute on function qcu.qcu_set_internal_context(text) from service_role;
revoke all on qcu._internal_guard from service_role;

-- 5. Enable Row Level Security (RLS) on every table in qcu.
alter table qcu._internal_guard            enable row level security;
alter table qcu.qcu_settings               enable row level security;
alter table qcu.campuses                   enable row level security;
alter table qcu.buildings                  enable row level security;
alter table qcu.colleges                   enable row level security;
alter table qcu.departments                enable row level security;
alter table qcu.users                      enable row level security;
alter table qcu.rooms                      enable row level security;
alter table qcu.academic_terms             enable row level security;
alter table qcu.recurring_class_schedules  enable row level security;
alter table qcu.schedule_exceptions        enable row level security;
alter table qcu.room_bookings_and_requests enable row level security;
alter table qcu.schedule_import_issues     enable row level security;
alter table qcu.approval_audit_logs        enable row level security;

-- Reference data: readable by any signed-in active QCU user.
drop policy if exists campuses_select on qcu.campuses;
create policy campuses_select on qcu.campuses for select to authenticated
  using (deleted_at is null and is_active and qcu.qcu_try_current_user_id() is not null);

drop policy if exists buildings_select on qcu.buildings;
create policy buildings_select on qcu.buildings for select to authenticated
  using (deleted_at is null and is_active and qcu.qcu_try_current_user_id() is not null);

drop policy if exists colleges_select on qcu.colleges;
create policy colleges_select on qcu.colleges for select to authenticated
  using (qcu.qcu_try_current_user_id() is not null);

drop policy if exists departments_select on qcu.departments;
create policy departments_select on qcu.departments for select to authenticated
  using (qcu.qcu_try_current_user_id() is not null);

drop policy if exists terms_select on qcu.academic_terms;
create policy terms_select on qcu.academic_terms for select to authenticated
  using (qcu.qcu_try_current_user_id() is not null);

drop policy if exists rooms_select on qcu.rooms;
create policy rooms_select on qcu.rooms for select to authenticated
  using (deleted_at is null and operational_status <> 'DECOMMISSIONED' and qcu.qcu_try_current_user_id() is not null);

drop policy if exists schedules_select on qcu.recurring_class_schedules;
create policy schedules_select on qcu.recurring_class_schedules for select to authenticated
  using (deleted_at is null and is_active and qcu.qcu_try_current_user_id() is not null);

drop policy if exists exceptions_select on qcu.schedule_exceptions;
create policy exceptions_select on qcu.schedule_exceptions for select to authenticated
  using (revoked_at is null and qcu.qcu_try_current_user_id() is not null);

-- Users: active directory rows (column-restricted above) or self.
drop policy if exists users_select on qcu.users;
create policy users_select on qcu.users for select to authenticated
  using (qcu.qcu_try_current_user_id() is not null and (auth_user_id = auth.uid() or (is_active and deleted_at is null)));

-- Bookings & requests:
--   • Official classes & maintenance windows are visible to all signed-in QCU users.
--   • Room requests are visible ONLY to their requester, authorised approvers, or
--     the Campus Admin / Facilities officer of that room's campus.
--   (General room availability is served via public.get_qcu_room_statuses.)
drop policy if exists bookings_select on qcu.room_bookings_and_requests;
create policy bookings_select on qcu.room_bookings_and_requests for select to authenticated
  using (
    qcu.qcu_try_current_user_id() is not null
    and (
      source in ('OFFICIAL_CLASS','MAINTENANCE')
      or requester_id = qcu.qcu_try_current_user_id()
      or qcu.qcu_can_current_user_approve(room_bookings_and_requests)
      or exists (
           select 1 from qcu.users me
             join qcu.rooms r on r.id = room_bookings_and_requests.room_id
            where me.id = qcu.qcu_try_current_user_id()
              and me.role in ('CAMPUS_ADMIN','FACILITIES')
              and me.campus_id = r.campus_id)
    )
  );

-- Audit logs: visible only to the requester, authorised approvers of that booking, or its Campus Admin.
drop policy if exists audit_select on qcu.approval_audit_logs;
create policy audit_select on qcu.approval_audit_logs for select to authenticated
  using (
    qcu.qcu_try_current_user_id() is not null
    and exists (
      select 1 from qcu.room_bookings_and_requests b
       where b.id = approval_audit_logs.booking_id
         and (
           b.requester_id = qcu.qcu_try_current_user_id()
           or qcu.qcu_can_current_user_approve(b)
           or exists (
                select 1 from qcu.users me
                  join qcu.rooms r on r.id = b.room_id
                 where me.id = qcu.qcu_try_current_user_id()
                   and me.role = 'CAMPUS_ADMIN'
                   and me.campus_id = r.campus_id)
         )
    )
  );

-- Registrar import issues: Registrar or Campus Admin (scoped to their campus) only.
drop policy if exists import_issues_select on qcu.schedule_import_issues;
create policy import_issues_select on qcu.schedule_import_issues for select to authenticated
  using (
    exists (
      select 1 from qcu.users me
       where me.id = qcu.qcu_try_current_user_id()
         and (me.role = 'REGISTRAR'
              or (me.role = 'CAMPUS_ADMIN'
                  and exists (select 1 from qcu.rooms r where r.id = schedule_import_issues.room_id and r.campus_id = me.campus_id)))
    )
  );

-- 6. Zero-impersonation auth.uid()-bound RPC wrappers in `public` (exposed to PostgREST).
-- No caller-supplied actor / requester / approver UUID parameter exists on any write RPC.

create or replace function public.get_my_profile()
returns table (
  id uuid, employee_no text, full_name text, email text, role qcu.user_role,
  department_id uuid, college_id uuid, campus_id uuid, is_active boolean)
language sql stable security definer set search_path = qcu, pg_temp as $$
  select u.id, u.employee_no, u.full_name, u.email, u.role,
         u.department_id, u.college_id, u.campus_id, u.is_active
    from qcu.users u
   where u.id = qcu.qcu_current_user_id()
$$;

create or replace function public.get_qcu_room_statuses(
  query_start             timestamptz,
  query_end               timestamptz,
  campus_id               uuid default null,
  building_id             uuid default null,
  min_capacity            int default 1,
  required_equipment      text[] default '{}',
  room_type_filter        qcu.room_type default null,
  floor_filter            int default null,
  include_non_requestable boolean default false)
returns table (
  room_id uuid, campus qcu.campus_code, building text, room_code text, display_name text,
  floor int, floor_label text, room_type qcu.room_type, capacity int, equipment text[],
  status qcu.room_display_status, status_reason text, occupant_source qcu.booking_source,
  occupant_title text, occupant_section text, occupant_professor text,
  occupant_from timestamptz, occupant_until timestamptz,
  next_title text, next_professor text, next_start timestamptz, next_end timestamptz,
  pending_request_count int, can_request boolean, capacity_verified boolean)
language plpgsql stable security definer set search_path = qcu, pg_temp as $$
begin
  perform qcu.qcu_current_user_id();  -- require an active linked QCU account
  return query
  select * from qcu.get_qcu_room_statuses(
    query_start, query_end, campus_id, building_id, min_capacity,
    required_equipment, room_type_filter, floor_filter, include_non_requestable);
end $$;

create or replace function public.submit_room_request(
  p_room          uuid,
  p_start         timestamptz,
  p_end           timestamptz,
  p_purpose       qcu.request_purpose,
  p_title         text,
  p_attendees     int,
  p_equipment     text[] default '{}',
  p_special_event boolean default false,
  p_remarks       text default null)
returns uuid
language plpgsql security definer set search_path = qcu, pg_temp as $$
begin
  return qcu.submit_room_request(
    qcu.qcu_current_user_id(), p_room, p_start, p_end, p_purpose,
    p_title, p_attendees, p_equipment, p_special_event, p_remarks);
end $$;

create or replace function public.approve_room_request(
  p_request_id uuid,
  p_remarks    text default null)
returns table (request_id uuid, final_status qcu.request_status, message text, auto_rejected_count int)
language plpgsql security definer set search_path = qcu, pg_temp as $$
begin
  return query
  select * from qcu.approve_room_request(p_request_id, qcu.qcu_current_user_id(), p_remarks);
end $$;

create or replace function public.reject_room_request(
  p_request_id uuid,
  p_reason     text)
returns qcu.request_status
language plpgsql security definer set search_path = qcu, pg_temp as $$
begin
  return qcu.reject_room_request(p_request_id, qcu.qcu_current_user_id(), p_reason);
end $$;

create or replace function public.cancel_room_request(
  p_request_id uuid,
  p_reason     text default null)
returns qcu.request_status
language plpgsql security definer set search_path = qcu, pg_temp as $$
begin
  return qcu.cancel_room_request(p_request_id, qcu.qcu_current_user_id(), p_reason);
end $$;

create or replace function public.check_in_reservation(p_request_id uuid)
returns qcu.request_status
language plpgsql security definer set search_path = qcu, pg_temp as $$
begin
  return qcu.check_in_reservation(p_request_id, qcu.qcu_current_user_id());
end $$;

create or replace function public.reassign_room_request(
  p_request_id uuid,
  p_new_room   uuid,
  p_remarks    text default null)
returns qcu.request_status
language plpgsql security definer set search_path = qcu, pg_temp as $$
begin
  return qcu.reassign_room_request(p_request_id, p_new_room, qcu.qcu_current_user_id(), p_remarks);
end $$;

create or replace function public.schedule_maintenance(
  p_room   uuid,
  p_start  timestamptz,
  p_end    timestamptz,
  p_reason text)
returns uuid
language plpgsql security definer set search_path = qcu, pg_temp as $$
begin
  return qcu.schedule_maintenance(p_room, p_start, p_end, p_reason, qcu.qcu_current_user_id());
end $$;

create or replace function public.get_approval_queue()
returns table (
  request_id uuid, room_code text, building text, starts_at timestamptz, ends_at timestamptz,
  requester text, purpose qcu.request_purpose, title text, attendees int,
  approval_level qcu.user_role, competing_pending int, waiting_for interval)
language plpgsql stable security definer set search_path = qcu, pg_temp as $$
begin
  return query
  select * from qcu.get_approval_queue(qcu.qcu_current_user_id());
end $$;

-- Lock down execute privileges on public RPC wrappers: authenticated only (never anon / public).
revoke all on function
  public.get_my_profile(),
  public.get_qcu_room_statuses(timestamptz, timestamptz, uuid, uuid, int, text[], qcu.room_type, int, boolean),
  public.submit_room_request(uuid, timestamptz, timestamptz, qcu.request_purpose, text, int, text[], boolean, text),
  public.approve_room_request(uuid, text),
  public.reject_room_request(uuid, text),
  public.cancel_room_request(uuid, text),
  public.check_in_reservation(uuid),
  public.reassign_room_request(uuid, uuid, text),
  public.schedule_maintenance(uuid, timestamptz, timestamptz, text),
  public.get_approval_queue()
from public, anon;

grant execute on function
  public.get_my_profile(),
  public.get_qcu_room_statuses(timestamptz, timestamptz, uuid, uuid, int, text[], qcu.room_type, int, boolean),
  public.submit_room_request(uuid, timestamptz, timestamptz, qcu.request_purpose, text, int, text[], boolean, text),
  public.approve_room_request(uuid, text),
  public.reject_room_request(uuid, text),
  public.cancel_room_request(uuid, text),
  public.check_in_reservation(uuid),
  public.reassign_room_request(uuid, uuid, text),
  public.schedule_maintenance(uuid, timestamptz, timestamptz, text),
  public.get_approval_queue()
to authenticated;

-- 7. Schedule housekeeping via pg_cron if enabled (never granted to authenticated/anon).
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('qcu-housekeeping', '* * * * *', 'select * from qcu.run_housekeeping()');
  else
    raise notice 'pg_cron not installed: enable pg_cron in Supabase Dashboard or invoke qcu.run_housekeeping() from a scheduled Edge Function using service_role.';
  end if;
end $$;
