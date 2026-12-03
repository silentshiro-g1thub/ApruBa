-- ════════════════════════════════════════════════════════════════════════════
-- QCU Room Availability & Request System — 001 schema
-- PostgreSQL 16+. Campus time: Asia/Manila (UTC+8, no DST).
--
-- Core idea: ONE ledger table (room_occupancy) holds every thing that actually
-- uses a room — registrar class sessions, APPROVED reservations, closures/
-- maintenance. Exclusion constraints on that ledger make overlaps physically
-- impossible. Room *requests* are a separate workflow table; a request touches
-- the ledger only at the moment a head approves it.
-- ════════════════════════════════════════════════════════════════════════════

create extension if not exists btree_gist;   -- "=" and "&&" in one GiST exclusion index
create extension if not exists pgcrypto;     -- gen_random_uuid()

-- ─────────────────────────────── Types ───────────────────────────────

create type room_category    as enum ('LECTURE','COMPUTER_LAB','SCIENCE_LAB','AVR','GYM');
create type room_state       as enum ('ACTIVE','UNDER_MAINTENANCE','DECOMMISSIONED');
create type app_role         as enum ('PROFESSOR','DEPT_HEAD','DEAN','CAMPUS_ADMIN','REGISTRAR','SYSTEM_ADMIN');
create type request_purpose  as enum ('MAKEUP_CLASS','EXAM','SEMINAR','ORG_EVENT','MEETING','OTHER');
create type request_status   as enum (
  'PENDING',      -- waiting for approval; never locks the room
  'CONFLICTED',   -- slot was claimed by an approved request / class / closure; revives if that is cancelled
  'APPROVED',     -- holds an active row in room_occupancy
  'REJECTED',     -- by an approver
  'WITHDRAWN',    -- by the requester before a decision
  'EXPIRED',      -- start time passed while still pending
  'CANCELLED',    -- approved, then cancelled or displaced (class/closure has priority)
  'COMPLETED',    -- approved and the time has passed
  'NO_SHOW'       -- approved, never checked in; room released
);
create type step_status      as enum ('PENDING','APPROVED','REJECTED','ESCALATED','VOID');
create type occupancy_source as enum ('CLASS','RESERVATION','BLOCK');
create type closure_scope    as enum ('ALL_CAMPUSES','CAMPUS','BUILDING','ROOM');
create type closure_kind     as enum ('HOLIDAY','SUSPENSION','MAINTENANCE','INSTITUTIONAL_EVENT');
create type display_status   as enum ('AVAILABLE','TAKEN','RESERVED','UNAVAILABLE');

-- Equipment tags are a closed vocabulary so filters can never silently miss on a typo.
create domain equipment_tags as text[] not null default '{}'
  check (value <@ array['projector','smart_tv','desktop_pcs','aircon','whiteboard',
                        'sound_system','microphone','smart_board','electric_fan']::text[]);

-- ─────────────────────────────── Settings ───────────────────────────────

create table app_settings (
  singleton            boolean primary key default true check (singleton),
  slot_minutes         int      not null default 15  check (slot_minutes in (5,10,15,30,60)),
  min_duration         interval not null default '30 minutes',
  max_duration         interval not null default '10 hours',
  min_lead_time        interval not null default '2 hours',   -- heads need time to decide
  booking_horizon      interval not null default '60 days',
  approval_sla         interval not null default '24 hours',  -- then escalate one level up
  checkin_opens_before interval not null default '15 minutes',
  no_show_grace        interval not null default '15 minutes',
  release_no_shows     boolean  not null default true,
  max_open_requests    int      not null default 20 check (max_open_requests > 0),  -- anti-hoarding
  check (min_duration > interval '0' and max_duration >= min_duration)
);
insert into app_settings default values;

-- ─────────────────────────── Organisation ───────────────────────────

create table campuses (
  id        smallint generated always as identity primary key,
  code      text not null unique check (code ~ '^[A-Z]{2,6}$'),
  name      text not null,
  timezone  text not null default 'Asia/Manila',
  is_active boolean not null default true
);

create table buildings (
  id        int generated always as identity primary key,
  campus_id smallint not null references campuses,
  code      text not null check (code ~ '^[A-Z0-9-]{1,12}$'),
  name      text not null,
  floors    smallint not null check (floors between 1 and 30),
  unique (campus_id, code),
  unique (id, campus_id)            -- target for the rooms (building, campus) consistency FK
);

create table colleges (
  id   smallint generated always as identity primary key,
  code text not null unique,
  name text not null
);

create table departments (
  id         smallint generated always as identity primary key,
  college_id smallint not null references colleges,
  code       text not null unique,
  name       text not null
);

create table app_users (
  id            uuid primary key default gen_random_uuid(),
  auth_user_id  uuid unique,                  -- Supabase auth.users.id (null until first login)
  employee_no   text not null unique,         -- QCU HR / MIS employee number
  full_name     text not null,
  email         text not null check (email ~* '^[^@\s]+@[^@\s]+$'),
  department_id smallint references departments,
  is_active     boolean not null default true,
  created_at    timestamptz not null default now()
);
create unique index app_users_email_ci on app_users (lower(email));

-- Roles are SCOPED (head of WHICH department, admin of WHICH campus) and DATED,
-- so acting/OIC appointments and term-to-term turnover need no code change.
create table user_roles (
  id            bigint generated always as identity primary key,
  user_id       uuid not null references app_users on delete cascade,
  role          app_role not null,
  department_id smallint references departments,
  college_id    smallint references colleges,
  campus_id     smallint references campuses,
  valid         daterange not null default daterange(current_date, null, '[)'),
  is_oic        boolean not null default false,          -- officer-in-charge (acting head)
  granted_by    uuid references app_users,
  constraint role_scope_shape check (
       (role in ('PROFESSOR','DEPT_HEAD') and department_id is not null and college_id is null and campus_id is null)
    or (role = 'DEAN'          and college_id is not null and department_id is null and campus_id is null)
    or (role = 'CAMPUS_ADMIN'  and campus_id  is not null and department_id is null and college_id is null)
    or (role in ('REGISTRAR','SYSTEM_ADMIN') and department_id is null and college_id is null and campus_id is null)),
  constraint valid_not_empty check (not isempty(valid)),
  -- One regular (non-OIC) head per department / dean per college at any date.
  constraint one_regular_head exclude using gist (
      role with =, (coalesce(department_id, -1)) with =, (coalesce(college_id, -1)) with =, valid with &&)
    where (role in ('DEPT_HEAD','DEAN') and not is_oic)
);
create index user_roles_lookup on user_roles (user_id, role);
create index user_roles_scope  on user_roles (role, department_id, college_id, campus_id);

-- ─────────────────────────────── Rooms ───────────────────────────────

create table rooms (
  id                     int generated always as identity primary key,
  campus_id              smallint not null,
  building_id            int not null,
  code                   text not null check (code ~ '^[A-Za-z0-9 -]{1,20}$'),
  name                   text,
  floor                  smallint not null check (floor between 0 and 30),
  category               room_category not null,
  capacity               int not null check (capacity between 1 and 3000),
  equipment              equipment_tags,
  equipment_out_of_order equipment_tags,
  is_accessible          boolean not null default false,   -- reachable without stairs
  state                  room_state not null default 'ACTIVE',
  owner_department_id    smallint references departments,  -- dept-managed labs need that head's approval
  created_at             timestamptz not null default now(),
  constraint broken_subset check (equipment_out_of_order <@ equipment),
  foreign key (building_id, campus_id) references buildings (id, campus_id),  -- campus can't drift from building
  unique (building_id, code)
);
-- Filter path: campus → category → capacity, carrying building/floor for index-only scans.
create index rooms_filter     on rooms (campus_id, category, capacity) include (building_id, floor, is_accessible)
  where state <> 'DECOMMISSIONED';
create index rooms_building   on rooms (building_id, floor) where state <> 'DECOMMISSIONED';
create index rooms_equipment  on rooms using gin (equipment);            -- equipment @> '{projector,aircon}'

-- ─────────────────────────── Academic calendar ───────────────────────────

create table academic_terms (
  id         smallint generated always as identity primary key,
  code       text not null unique,              -- e.g. 'AY2026-2027-1'
  name       text not null,
  dates      daterange not null check (not isempty(dates) and not upper_inf(dates)),
  is_current boolean not null default false,
  constraint terms_dont_overlap exclude using gist (dates with &&)
);
create unique index one_current_term on academic_terms (is_current) where is_current;

-- Missing row = closed that day. iso_dow: 1 = Monday … 7 = Sunday.
create table operating_hours (
  campus_id smallint not null references campuses,
  iso_dow   smallint not null check (iso_dow between 1 and 7),
  opens     time not null,
  closes    time not null,
  primary key (campus_id, iso_dow),
  check (closes > opens)
);

-- Holidays, typhoon suspensions, building shutdowns, room maintenance.
-- Materialised into room_occupancy as BLOCK rows per affected room (see declare_closure).
create table closures (
  id          bigint generated always as identity primary key,
  scope       closure_scope not null,
  campus_id   smallint references campuses,
  building_id int references buildings,
  room_id     int references rooms,
  kind        closure_kind not null,
  period      tstzrange not null,
  reason      text not null check (length(reason) >= 3),
  created_by  uuid references app_users,
  created_at  timestamptz not null default now(),
  lifted_at   timestamptz,
  constraint closure_period check (not isempty(period) and lower_inc(period) and not upper_inc(period)
                                   and not lower_inf(period) and not upper_inf(period)),
  constraint closure_scope_shape check (
       (scope = 'ALL_CAMPUSES' and campus_id is null and building_id is null and room_id is null)
    or (scope = 'CAMPUS'   and campus_id is not null and building_id is null and room_id is null)
    or (scope = 'BUILDING' and building_id is not null and room_id is null)
    or (scope = 'ROOM'     and room_id is not null))
);
create index closures_period on closures using gist (period) where lifted_at is null;

-- ─────────────────── Registrar / MIS master schedule ───────────────────
-- Imported, never edited by professors. Highest priority occupant of a room.

create table registrar_imports (
  id          bigint generated always as identity primary key,
  term_id     smallint not null references academic_terms,
  imported_by uuid references app_users,
  created_at  timestamptz not null default now(),
  applied_at  timestamptz,
  summary     jsonb
);

-- Raw rows exactly as exported from MIS (all text). Validated before anything touches real tables.
create table registrar_staging (
  import_id     bigint not null references registrar_imports on delete cascade,
  line_no       int not null,
  mis_ref       text,
  subject_code  text,
  section       text,
  employee_no   text,           -- blank = faculty TBA
  campus_code   text,
  building_code text,
  room_code     text,           -- blank = room TBA
  days          text,           -- 'MWF', 'TTh', 'S', 'M-W-F' …
  start_time    text,
  end_time      text,
  primary key (import_id, line_no)
);

create table class_schedules (
  id           bigint generated always as identity primary key,
  term_id      smallint not null references academic_terms,
  mis_ref      text not null,                    -- MIS primary key; upsert target
  subject_code text not null,
  section      text not null,
  professor_id uuid references app_users,        -- null = TBA faculty
  campus_id    smallint not null references campuses,
  room_id      int references rooms,             -- null = TBA room
  iso_days     smallint[] not null check (iso_days <@ '{1,2,3,4,5,6,7}'::smallint[] and cardinality(iso_days) between 1 and 7),
  start_time   time not null,
  end_time     time not null,
  is_active    boolean not null default true,
  import_id    bigint references registrar_imports,
  updated_at   timestamptz not null default now(),
  unique (term_id, mis_ref),
  check (end_time > start_time)
);
create index class_schedules_room on class_schedules (room_id) where is_active;
create index class_schedules_prof on class_schedules (professor_id) where is_active;

-- ─────────────────────────── Room requests (workflow) ───────────────────────────

create sequence room_request_no_seq;

create table room_requests (
  id                 bigint generated always as identity primary key,
  request_no         text not null unique
                     default 'RR-' || to_char(now() at time zone 'Asia/Manila', 'YYYY') || '-' || lpad(nextval('room_request_no_seq')::text, 6, '0'),
  requester_id       uuid not null references app_users,   -- who filed it (may be a secretary)
  professor_id       uuid not null references app_users,   -- who will hold the session
  room_id            int  not null references rooms,
  slot               tstzrange not null,
  purpose            request_purpose not null,
  title              text not null check (length(btrim(title)) between 3 and 200),
  details            text,
  expected_attendees int not null check (expected_attendees between 1 and 3000),
  required_equipment equipment_tags,
  series_id          uuid,                                 -- weekly make-up series
  status             request_status not null default 'PENDING',
  conflict_reason    text,
  conflicting_occupancy_id bigint,
  cancel_reason      text,
  decided_by         uuid references app_users,
  decided_at         timestamptz,
  decision_note      text,
  client_key         text,                                 -- idempotency key from the app
  version            int not null default 1,               -- optimistic concurrency
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),

  constraint request_slot_half_open check (not isempty(slot) and lower_inc(slot) and not upper_inc(slot)
                                           and not lower_inf(slot) and not upper_inf(slot)),
  constraint no_self_decision check (decided_by is null or (decided_by <> requester_id and decided_by <> professor_id)),
  constraint decided_needs_decider check (status not in ('APPROVED','REJECTED') or decided_by is not null),
  constraint conflicted_needs_reason check (status <> 'CONFLICTED' or conflict_reason is not null),
  unique (requester_id, client_key),
  -- Literal second guard: two APPROVED requests can never overlap in one room,
  -- independent of the occupancy ledger.
  constraint no_overlapping_approved exclude using gist (room_id with =, slot with &&) where (status = 'APPROVED')
);
create index room_requests_open_slot on room_requests using gist (room_id, slot) where status in ('PENDING','CONFLICTED');
create index room_requests_prof_open on room_requests using gist (professor_id, slot) where status in ('PENDING','CONFLICTED');
create index room_requests_mine      on room_requests (requester_id, created_at desc);
create index room_requests_due       on room_requests (status, (lower(slot)));

-- Hierarchical approval: one row per level. Only the lowest-numbered PENDING step is actionable.
create table approval_steps (
  id            bigint generated always as identity primary key,
  request_id    bigint not null references room_requests on delete cascade,
  step_no       smallint not null check (step_no between 1 and 9),
  required_role app_role not null check (required_role in ('DEPT_HEAD','DEAN','CAMPUS_ADMIN')),
  department_id smallint references departments,
  college_id    smallint references colleges,
  campus_id     smallint references campuses,
  requester_id  uuid not null,     -- denormalised so the CHECK below needs no join
  professor_id  uuid not null,
  status        step_status not null default 'PENDING',
  decided_by    uuid references app_users,
  decided_at    timestamptz,
  note          text,
  due_at        timestamptz not null,
  escalated_from bigint references approval_steps,
  created_at    timestamptz not null default now(),
  constraint step_scope_shape check (
       (required_role = 'DEPT_HEAD'    and department_id is not null)
    or (required_role = 'DEAN'         and college_id    is not null)
    or (required_role = 'CAMPUS_ADMIN' and campus_id     is not null)),
  constraint no_self_approval check (decided_by is null or (decided_by <> requester_id and decided_by <> professor_id)),
  constraint decided_shape check ((status in ('APPROVED','REJECTED')) = (decided_by is not null))
);
create unique index one_open_step_per_level on approval_steps (request_id, step_no) where status = 'PENDING';
create index approval_steps_inbox on approval_steps (required_role, department_id, college_id, campus_id) where status = 'PENDING';
create index approval_steps_due   on approval_steps (due_at) where status = 'PENDING';

-- ─────────────────────── THE LEDGER: who is using which room, when ───────────────────────

create table room_occupancy (
  id                bigint generated always as identity primary key,
  room_id           int references rooms,             -- null only for TBA-room classes (still block the professor)
  slot              tstzrange not null,
  source            occupancy_source not null,
  class_schedule_id bigint references class_schedules on delete cascade,
  request_id        bigint references room_requests,
  closure_id        bigint references closures,
  professor_id      uuid references app_users,
  label             text not null,
  is_active         boolean not null default true,
  checked_in_at     timestamptz,
  ended_reason      text,
  cancelled_by_closure_id bigint references closures,
  created_at        timestamptz not null default now(),

  constraint occ_slot_half_open check (not isempty(slot) and lower_inc(slot) and not upper_inc(slot)
                                       and not lower_inf(slot) and not upper_inf(slot)),
  constraint occ_source_link check (
       (source = 'CLASS'       and class_schedule_id is not null and request_id is null and closure_id is null)
    or (source = 'RESERVATION' and request_id is not null and class_schedule_id is null and closure_id is null and room_id is not null)
    or (source = 'BLOCK'       and closure_id is not null and class_schedule_id is null and request_id is null and room_id is not null)),
  constraint occ_checkin_only_reservations check (checked_in_at is null or source = 'RESERVATION'),

  -- THE guards. Half-open ranges: 07:00–10:00 and 10:00–13:00 do not overlap.
  constraint no_room_double_booking exclude using gist (room_id with =, slot with &&)
    where (is_active and room_id is not null),
  constraint no_professor_double_booking exclude using gist (professor_id with =, slot with &&)
    where (is_active and professor_id is not null)
);
create unique index occ_one_per_request   on room_occupancy (request_id) where request_id is not null and is_active;
create unique index occ_one_session_start on room_occupancy (class_schedule_id, lower(slot)) where source = 'CLASS';
create unique index occ_one_block_per_room on room_occupancy (closure_id, room_id) where source = 'BLOCK';
create index occ_active_slot on room_occupancy using gist (slot) where is_active;   -- "what's happening now" across campus

-- ─────────────────────────── Audit + notifications ───────────────────────────

create table request_events (            -- append-only history of every request change
  id          bigint generated always as identity primary key,
  request_id  bigint not null references room_requests on delete cascade,
  at          timestamptz not null default now(),
  actor_id    uuid,
  from_status request_status,
  to_status   request_status not null,
  note        text,
  snapshot    jsonb not null
);
create index request_events_request on request_events (request_id, at);

-- Transactional outbox: written in the same transaction as the change, sent by a worker.
create table notification_outbox (
  id           bigint generated always as identity primary key,
  recipient_id uuid not null references app_users,
  kind         text not null,
  payload      jsonb not null,
  created_at   timestamptz not null default now(),
  sent_at      timestamptz,
  attempts     int not null default 0
);
create index notification_outbox_unsent on notification_outbox (created_at) where sent_at is null;
