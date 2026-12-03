-- =====================================================================================
-- QCU Room Availability & Request System — 01_schema.sql
-- PostgreSQL 16+. Campus time: Asia/Manila (PHT, UTC+8, no daylight saving).
--
-- Core idea: every use of a room (official class meeting, approved request, maintenance)
-- is ONE row in room_bookings_and_requests, so ONE partial GIST exclusion constraint makes
-- double-booking physically impossible. Professors never write that table directly; they
-- submit requests through functions, and only an authorised head can approve them.
-- =====================================================================================

create extension if not exists btree_gist;          -- "=" on uuid + "&&" on tstzrange in one GIST index

create schema if not exists qcu;
set search_path = qcu, extensions, public;

-- ───────────────────────────── Enumerations ─────────────────────────────

create type user_role       as enum ('PROFESSOR','DEPT_HEAD','DEAN','CAMPUS_ADMIN','FACILITIES','REGISTRAR','SYSTEM');
create type campus_code     as enum ('SAN_BARTOLOME','BATASAN','SAN_FRANCISCO');
create type room_type       as enum (
  -- bookable teaching / event spaces
  'LECTURE','COMPUTER_LAB','SCIENCE_LAB','ROBOTICS_LAB','ENGINEERING_LAB','AVR','MULTIPURPOSE','AUXILIARY','GYM',
  -- service spaces: listed for completeness, never requestable
  'OFFICE','LIBRARY','CLINIC','FACULTY_ROOM','CAFE');
create type room_state      as enum ('ACTIVE','UNDER_MAINTENANCE','DECOMMISSIONED');      -- long-term condition of a room
create type booking_source  as enum ('OFFICIAL_CLASS','ROOM_REQUEST','MAINTENANCE');
create type request_status  as enum (
  'PENDING',             -- submitted, waiting for a head. Never blocks the room.
  'APPROVED',            -- locks the room
  'CHECKED_IN',          -- professor is in the room; locks it
  'COMPLETED',           -- finished (or released early)
  'NO_SHOW',             -- approved but nobody checked in within the grace period
  'REJECTED',            -- a head said no (reason required)
  'REJECTED_CONFLICT',   -- auto-rejected: another approval / class / maintenance / closure took the slot
  'CANCELLED',           -- withdrawn by requester, or class meeting cancelled by an exception
  'EXPIRED',             -- still pending (or awaiting reassignment) when its window passed
  'NEEDS_REASSIGNMENT',  -- was approved/scheduled, then displaced by maintenance, closure or a class
  'SCHEDULED'            -- active official class meeting or maintenance window; locks the room
);
create type request_purpose as enum ('MAKEUP_CLASS','EXAM','SEMINAR','ORG_EVENT','MEETING','OTHER');
create type exception_kind  as enum ('HOLIDAY','SUSPENSION','CLASS_CANCELLED','ROOM_REASSIGNMENT','TIME_CHANGE');
create type room_display_status as enum ('AVAILABLE','TAKEN','RESERVED','MAINTENANCE','CLOSED');

-- Statuses that hold a room. Keep in sync with the EXCLUDE predicate below.
create function qcu_blocking_statuses() returns request_status[]
language sql immutable parallel safe set search_path = qcu, pg_temp as
$$ select array['APPROVED','CHECKED_IN','SCHEDULED']::qcu.request_status[] $$;

-- QCU floor label helper (Ground Floor = 1, handles 0 = Basement and 21st/22nd/23rd cleanly).
create function qcu_floor_label(p_floor int) returns text
language sql immutable parallel safe set search_path = qcu, pg_temp as $$
  select case
    when p_floor = 0 then 'Basement'
    when p_floor = 1 then 'Ground Floor'
    when (p_floor % 100) between 11 and 13 then p_floor || 'th Floor'
    when (p_floor % 10) = 1 then p_floor || 'st Floor'
    when (p_floor % 10) = 2 then p_floor || 'nd Floor'
    when (p_floor % 10) = 3 then p_floor || 'rd Floor'
    else p_floor || 'th Floor'
  end
$$;

-- ───────────────────────────── Internal trust token ─────────────────────────────
-- Unreadable by non-owner roles (qcu_app, qcu_registrar, authenticated, anon).
-- SECURITY DEFINER functions pair qcu.context with this secret so callers cannot spoof
-- internal contexts (REGISTRAR_SYNC, FACILITIES, REASSIGN, HOUSEKEEPING, EARLY_RELEASE)
-- via SET LOCAL qcu.context.

create table _internal_guard (
  singleton boolean primary key default true check (singleton),
  secret    text not null default replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '')
);
insert into _internal_guard default values;
revoke all on _internal_guard from public;

-- ───────────────────────────── Settings ─────────────────────────────

create table qcu_settings (
  key         text primary key,
  value       text not null,
  description text not null
);
insert into qcu_settings values
  ('no_show_grace',          '15 minutes', 'Approved bookings not checked in by start + this are released'),
  ('checkin_opens_before',   '15 minutes', 'Earliest check-in before start'),
  ('escalation_after',       '48 hours',   'Pending this long without a decision moves up one approval level'),
  ('min_lead_time',          '30 minutes', 'Requests must start at least this far in the future'),
  ('max_advance',            '60 days',    'Requests may not start further ahead than this'),
  ('max_pending_per_user',   '10',         'Open (future) pending requests per requester'),
  ('max_status_window',      '31 days',    'Largest window get_qcu_room_statuses accepts'),
  ('allow_time_travel',      'false',      'TEST ONLY: lets a session override now() with SET qcu.now. Keep false in production.');

-- ───────────────────────────── Organisation ─────────────────────────────

create table campuses (
  id          uuid primary key default gen_random_uuid(),
  code        campus_code not null unique,
  name        text not null check (length(trim(name)) > 0),
  address     text,
  is_active   boolean not null default true,
  created_at  timestamptz not null default now(),
  deleted_at  timestamptz
);

create table buildings (
  id          uuid primary key default gen_random_uuid(),
  campus_id   uuid not null references campuses(id),
  code        text not null check (length(trim(code)) > 0),
  name        text not null check (length(trim(name)) > 0),
  floor_count int  not null check (floor_count between 1 and 30),
  is_active   boolean not null default true,
  created_at  timestamptz not null default now(),
  deleted_at  timestamptz,
  unique (id, campus_id)                                -- target for rooms' consistency FK
);
create unique index buildings_code_uq on buildings (campus_id, lower(code)) where deleted_at is null;

create table colleges (
  id    uuid primary key default gen_random_uuid(),
  code  text not null unique check (length(trim(code)) > 0),
  name  text not null check (length(trim(name)) > 0)
);

create table departments (
  id          uuid primary key default gen_random_uuid(),
  college_id  uuid not null references colleges(id),
  code        text not null unique check (length(trim(code)) > 0),
  name        text not null check (length(trim(name)) > 0)
);

create table users (
  id            uuid primary key default gen_random_uuid(),
  employee_no   text not null unique check (length(trim(employee_no)) > 0),
  full_name     text not null check (length(trim(full_name)) > 0),
  email         text not null,
  role          user_role not null,
  department_id uuid references departments(id),
  college_id    uuid references colleges(id),           -- required for deans
  campus_id     uuid references campuses(id),           -- required for campus admins / facilities
  is_active     boolean not null default true,
  created_at    timestamptz not null default now(),
  deleted_at    timestamptz,
  check (role not in ('PROFESSOR','DEPT_HEAD') or department_id is not null),
  check (role <> 'DEAN' or college_id is not null),
  check (role not in ('CAMPUS_ADMIN','FACILITIES') or campus_id is not null),
  check (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$')
);
create unique index users_email_uq on users (lower(email)) where deleted_at is null;
-- One sitting head per department, one sitting dean per college.
create unique index one_dept_head_uq on users (department_id) where role = 'DEPT_HEAD' and is_active and deleted_at is null;
create unique index one_dean_uq      on users (college_id)    where role = 'DEAN'      and is_active and deleted_at is null;

-- ───────────────────────────── Rooms ─────────────────────────────

create table rooms (
  id                       uuid primary key default gen_random_uuid(),
  building_id              uuid not null,
  campus_id                uuid not null,                -- denormalised for fast filtering; FK below keeps it honest
  room_code                text not null check (length(trim(room_code)) > 0),
  display_name             text,                         -- e.g. 'Speaker Feliciano Belmonte Center for Professional Continuing Education'
  floor                    int  not null check (floor between 0 and 30),   -- QCU convention: Ground Floor = 1
  floor_label              text,                         -- 'Ground Floor', '2nd Floor', …
  room_type                room_type not null,
  capacity                 int  not null check (capacity > 0 and capacity <= 2000),
  capacity_verified        boolean not null default false,  -- false = placeholder until Facilities confirms a head count
  equipment                text[] not null default '{}',
  broken_equipment         text[] not null default '{}',
  managing_department_id   uuid references departments(id),   -- e.g. CS owns its computer labs; that head approves
  requires_campus_admin_approval boolean not null default false,
  is_requestable           boolean not null default true,
  is_accessible            boolean not null default false,     -- reachable without stairs
  operational_status       room_state not null default 'ACTIVE',
  created_at               timestamptz not null default now(),
  updated_at               timestamptz not null default now(),
  deleted_at               timestamptz,
  unique (id, campus_id),                                -- target for recurring_class_schedules consistency FK
  foreign key (building_id, campus_id) references buildings (id, campus_id),
  constraint equipment_known check (equipment <@ array['projector','smart_tv','desktop_pcs','aircon','whiteboard',
                                                       'sound_system','microphone','lab_fixtures','electric_fans']),
  constraint broken_is_subset check (broken_equipment <@ equipment),
  constraint big_venues_need_admin check (room_type not in ('AVR','GYM','MULTIPURPOSE') or requires_campus_admin_approval),
  constraint service_rooms_not_requestable check (
    room_type not in ('OFFICE','LIBRARY','CLINIC','FACULTY_ROOM','CAFE') or not is_requestable)
);
create unique index rooms_code_uq on rooms (building_id, lower(room_code)) where deleted_at is null;
-- Multi-criteria filtering (campus → building → floor → type → capacity), live rooms only.
create index rooms_filter_idx      on rooms (campus_id, building_id, floor, room_type, capacity)
  where deleted_at is null and operational_status <> 'DECOMMISSIONED';
create index rooms_type_cap_idx    on rooms (campus_id, room_type, capacity)
  where deleted_at is null and operational_status <> 'DECOMMISSIONED';
create index rooms_equipment_gin   on rooms using gin (equipment);

-- ───────────────────────────── Academic calendar ─────────────────────────────

create table academic_terms (
  id        uuid primary key default gen_random_uuid(),
  code      text not null unique check (length(trim(code)) > 0), -- e.g. 2026-2027-1
  name      text not null check (length(trim(name)) > 0),
  starts_on date not null,
  ends_on   date not null,
  check (ends_on > starts_on)
);

-- Registrar / MIS master schedule. Never edited for one-day changes: use schedule_exceptions.
create table recurring_class_schedules (
  id             uuid primary key default gen_random_uuid(),
  term_id        uuid not null references academic_terms(id),
  mis_ref        text not null,                          -- id in the registrar/MIS export
  subject_code   text not null,
  subject_title  text not null,
  section        text not null,
  professor_id   uuid not null references users(id),
  campus_id      uuid not null references campuses(id),
  room_id        uuid references rooms(id),              -- null = room TBA
  days           smallint[] not null,                    -- 0 = Sunday … 6 = Saturday (Postgres dow)
  start_time     time not null,
  end_time       time not null,
  starts_on      date not null,
  ends_on        date not null,
  is_active      boolean not null default true,
  imported_at    timestamptz not null default now(),
  deleted_at     timestamptz,
  unique (term_id, mis_ref),
  foreign key (room_id, campus_id) references rooms (id, campus_id),
  check (cardinality(days) between 1 and 7 and days <@ array[0,1,2,3,4,5,6]::smallint[]),
  check (end_time > start_time),
  check (start_time >= '06:00' and end_time <= '21:00'),
  check (ends_on >= starts_on)
);
create index schedules_room_idx   on recurring_class_schedules (room_id) where is_active;
create index schedules_prof_idx   on recurring_class_schedules (professor_id) where is_active;
create index schedules_window_idx on recurring_class_schedules (campus_id, starts_on, ends_on)
  where is_active and deleted_at is null;

-- One-day overrides: holidays, suspensions, cancelled meetings, room swaps, time changes.
create table schedule_exceptions (
  id              uuid primary key default gen_random_uuid(),
  kind            exception_kind not null,
  exception_date  date not null,
  campus_id       uuid references campuses(id),          -- null = every QCU campus (city/national)
  schedule_id     uuid references recurring_class_schedules(id),
  new_room_id     uuid references rooms(id),
  new_start_time  time,
  new_end_time    time,
  closes_from     time,                                  -- suspensions "from 12:00 noon"; null = whole day
  reason          text not null check (length(trim(reason)) > 0),
  created_by      uuid not null references users(id),
  created_at      timestamptz not null default now(),
  revoked_at      timestamptz,                           -- revoke instead of delete
  revoked_by      uuid references users(id),
  check (kind not in ('HOLIDAY','SUSPENSION')
         or (schedule_id is null and new_room_id is null and new_start_time is null and new_end_time is null)),
  check (kind in ('HOLIDAY','SUSPENSION') or schedule_id is not null),
  check (kind <> 'ROOM_REASSIGNMENT' or (new_room_id is not null and new_start_time is null and new_end_time is null)),
  check (kind <> 'TIME_CHANGE'
         or (new_start_time is not null and new_end_time is not null
             and new_end_time > new_start_time
             and new_start_time >= '06:00' and new_end_time <= '21:00')),
  check (closes_from is null or (kind = 'SUSPENSION' and closes_from >= '00:00' and closes_from < '24:00')),
  check ((revoked_at is null) = (revoked_by is null))
);
create unique index one_live_exception_per_meeting on schedule_exceptions (schedule_id, exception_date)
  where schedule_id is not null and revoked_at is null;
create index exceptions_closure_idx on schedule_exceptions (exception_date, campus_id)
  where kind in ('HOLIDAY','SUSPENSION') and revoked_at is null;

-- ───────────────────────────── The occupancy ledger ─────────────────────────────

-- Operating hours 06:00–21:00 PHT, same calendar day. Marked STABLE (not IMMUTABLE)
-- because named IANA timezone lookups depend on tzdata.
create function qcu_within_hours(slot tstzrange) returns boolean
language sql stable parallel safe set search_path = qcu, pg_temp as $$
  select (lower(slot) at time zone 'Asia/Manila')::date = ((upper(slot) - interval '1 microsecond') at time zone 'Asia/Manila')::date
     and (lower(slot) at time zone 'Asia/Manila')::time >= time '06:00'
     and (upper(slot) at time zone 'Asia/Manila') <= (lower(slot) at time zone 'Asia/Manila')::date + time '21:00'
$$;

create table room_bookings_and_requests (
  id                      uuid primary key default gen_random_uuid(),
  source                  booking_source not null,
  status                  request_status not null,
  room_id                 uuid references rooms(id),
  time_slot               tstzrange not null,
  -- official classes
  schedule_id             uuid references recurring_class_schedules(id),
  session_date            date,
  -- who: professor for classes and requests, facilities officer for maintenance
  requester_id            uuid not null references users(id),
  purpose                 request_purpose,
  title                   text not null check (length(trim(title)) > 0),
  section                 text,
  expected_attendees      int check (expected_attendees > 0),
  required_equipment      text[] not null default '{}',
  is_special_event        boolean not null default false,
  -- approval routing
  approval_level          user_role,
  approving_department_id uuid references departments(id),
  approver_id             uuid references users(id),
  decided_at              timestamptz,
  decision_remarks        text,
  conflict_reason         text,
  conflicting_booking_id  uuid references room_bookings_and_requests(id),
  escalated_at            timestamptz,
  -- lifecycle
  checked_in_at           timestamptz,
  released_at             timestamptz,
  original_room_id        uuid references rooms(id),
  created_at              timestamptz not null default now(),
  updated_at              timestamptz not null default now(),

  -- Edge 4 + 5: half-open, finite, non-empty, start < end.
  constraint slot_half_open check (
    not isempty(time_slot) and lower_inc(time_slot) and not upper_inc(time_slot)
    and not lower_inf(time_slot) and not upper_inf(time_slot) and lower(time_slot) < upper(time_slot)),
  -- Edge 5: 06:00–21:00 PHT unless an authorised special event (routed to the campus admin) or maintenance.
  constraint within_operating_hours check (source = 'MAINTENANCE' or is_special_event or qcu_within_hours(time_slot)),
  constraint special_event_needs_admin check (not is_special_event or approval_level = 'CAMPUS_ADMIN'),
  -- Edge 3: official classes are linked to the master schedule and nothing else is.
  constraint class_link check ((source = 'OFFICIAL_CLASS') = (schedule_id is not null and session_date is not null)),
  constraint room_required check (source = 'OFFICIAL_CLASS' or room_id is not null),
  constraint request_fields check (source <> 'ROOM_REQUEST'
    or (purpose is not null and expected_attendees is not null
        and approval_level in ('DEPT_HEAD','DEAN','CAMPUS_ADMIN')
        and (approval_level = 'CAMPUS_ADMIN' or approving_department_id is not null))),
  constraint status_fits_source check (
       (source = 'ROOM_REQUEST'   and status <> 'SCHEDULED')
    or (source = 'OFFICIAL_CLASS' and status in ('SCHEDULED','CANCELLED','NEEDS_REASSIGNMENT','COMPLETED'))
    or (source = 'MAINTENANCE'    and status in ('SCHEDULED','CANCELLED','COMPLETED'))),
  -- Edge 2: nobody approves their own request.
  constraint no_self_approval check (approver_id is null or approver_id <> requester_id),
  constraint decision_recorded check (status not in ('APPROVED','REJECTED') or source <> 'ROOM_REQUEST'
    or (approver_id is not null and decided_at is not null)),
  constraint rejection_has_reason check (status <> 'REJECTED' or length(trim(coalesce(decision_remarks,''))) > 0),
  constraint conflict_has_reason check (status not in ('REJECTED_CONFLICT','NEEDS_REASSIGNMENT') or conflict_reason is not null),
  constraint checkin_recorded check (status <> 'CHECKED_IN' or checked_in_at is not null),

  -- Edge 1 + 7: THE guard. Only room-holding statuses take part; PENDING, REJECTED, CANCELLED,
  -- EXPIRED, NO_SHOW … never block. Two heads approving the same slot in the same millisecond:
  -- one commit wins, the other gets SQLSTATE 23P01.
  constraint no_double_booking exclude using gist (room_id with =, time_slot with &&)
    where (status in ('APPROVED','CHECKED_IN','SCHEDULED')),
  -- A professor cannot spam duplicate pending requests for the same room and time.
  constraint no_duplicate_pending exclude using gist (requester_id with =, room_id with =, time_slot with &&)
    where (status = 'PENDING' and source = 'ROOM_REQUEST')
);

create unique index class_session_uq   on room_bookings_and_requests (schedule_id, session_date) where source = 'OFFICIAL_CLASS';
create index pending_by_room_gist      on room_bookings_and_requests using gist (room_id, time_slot) where status = 'PENDING';
create index approval_queue_idx        on room_bookings_and_requests (approval_level, lower(time_slot)) where status = 'PENDING';
create index pending_start_idx         on room_bookings_and_requests (lower(time_slot)) where status = 'PENDING';
create index noshow_sweep_idx          on room_bookings_and_requests (lower(time_slot)) where status = 'APPROVED' and checked_in_at is null;
create index active_room_start_idx     on room_bookings_and_requests (room_id, lower(time_slot))
  where status in ('APPROVED','CHECKED_IN','SCHEDULED');
create index active_end_idx            on room_bookings_and_requests (upper(time_slot))
  where status in ('CHECKED_IN','SCHEDULED','NEEDS_REASSIGNMENT');
create index pending_escalation_idx    on room_bookings_and_requests (coalesce(escalated_at, created_at))
  where status = 'PENDING' and approval_level in ('DEPT_HEAD','DEAN');
create index active_slot_gist          on room_bookings_and_requests using gist (time_slot)
  where status in ('PENDING','APPROVED','CHECKED_IN','SCHEDULED');
create index by_requester_idx          on room_bookings_and_requests (requester_id, lower(time_slot) desc);
create index conflicting_idx           on room_bookings_and_requests (conflicting_booking_id) where conflicting_booking_id is not null;

-- Registrar data problems found during sync (double-assigned rooms, class vs maintenance, …).
create table schedule_import_issues (
  id            bigint generated always as identity primary key,
  schedule_id   uuid not null references recurring_class_schedules(id),
  session_date  date not null,
  room_id       uuid references rooms(id),
  issue         text not null,
  detected_at   timestamptz not null default now(),
  resolved_at   timestamptz
);
create unique index import_issues_open_uq on schedule_import_issues (schedule_id, session_date, room_id)
  nulls not distinct where resolved_at is null;

-- ───────────────────────────── Edge 11: immutable audit trail ─────────────────────────────

create table approval_audit_logs (
  id                     bigint generated always as identity primary key,
  booking_id             uuid not null references room_bookings_and_requests(id),
  action                 text not null,          -- SUBMITTED, APPROVED, REJECTED, AUTO_REJECTED_CONFLICT, ESCALATED, …
  from_status            request_status,
  to_status              request_status not null,
  actor_id               uuid references users(id),   -- null when the system acted
  actor_role             user_role not null,
  triggered_by_id        uuid references users(id),   -- whose action caused a system transition
  remarks                text,
  conflicting_booking_id uuid,
  old_room_id            uuid,
  new_room_id            uuid,
  old_time_slot          tstzrange,
  new_time_slot          tstzrange,
  approval_level         user_role,
  db_user                text not null default current_user,
  occurred_at            timestamptz not null default clock_timestamp()
);
create index audit_booking_idx on approval_audit_logs (booking_id, occurred_at);
create index audit_actor_idx   on approval_audit_logs (actor_id, occurred_at) where actor_id is not null;
