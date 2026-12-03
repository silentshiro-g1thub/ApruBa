-- =====================================================================================
-- QCU Room Availability & Request System — 02_logic.sql
-- Helpers, guard triggers, audit, conflict cascade, registrar sync, request workflow,
-- head approval, maintenance, housekeeping.
--
-- Error codes for the app (SQLSTATE):
--   QC403 not allowed   QC404 not found   QC409 conflict/state   QC422 invalid input   QC429 quota
--   23P01 exclusion_violation (only ever reaches the app if a write bypassed these functions)
-- =====================================================================================
set search_path = qcu, extensions, public;

-- ───────────────────────────── Helpers ─────────────────────────────

create function qcu_setting(p_key text) returns text
language sql stable set search_path = qcu, pg_temp as
$$ select value from qcu.qcu_settings where key = p_key $$;

create function qcu_setting_interval(p_key text) returns interval
language sql stable set search_path = qcu, pg_temp as
$$ select value::interval from qcu.qcu_settings where key = p_key $$;

-- now(), unless tests explicitly enabled time travel (never in production).
create function qcu_now() returns timestamptz
language sql stable set search_path = qcu, pg_temp as $$
  select case when qcu.qcu_setting('allow_time_travel') = 'true'
               and nullif(current_setting('qcu.now', true), '') is not null
              then current_setting('qcu.now', true)::timestamptz
              else now() end
$$;

-- Local date + local times → half-open PHT range.
-- Marked STABLE (not IMMUTABLE) because named IANA timezone lookups depend on tzdata.
create function qcu_slot(d date, t1 time, t2 time) returns tstzrange
language sql stable parallel safe set search_path = qcu, pg_temp as
$$ select tstzrange((d + t1) at time zone 'Asia/Manila', (d + t2) at time zone 'Asia/Manila', '[)') $$;

-- From a local time on a date to the next local midnight.
create function qcu_day_range(d date, from_time time default '00:00') returns tstzrange
language sql stable parallel safe set search_path = qcu, pg_temp as
$$ select tstzrange((d + from_time) at time zone 'Asia/Manila', (d + 1)::timestamp at time zone 'Asia/Manila', '[)') $$;

create function qcu_role_rank(r user_role) returns int
language sql immutable parallel safe set search_path = qcu, pg_temp as
$$ select case r when 'DEPT_HEAD' then 1 when 'DEAN' then 2 when 'CAMPUS_ADMIN' then 3 else 0 end $$;

-- Is this booking still holding its room at time p_at? (lazy no-show release, no cron needed)
create function qcu_is_live_lock(b_status request_status, b_slot tstzrange, b_checked_in timestamptz, p_at timestamptz)
returns boolean language sql stable set search_path = qcu, pg_temp as $$
  select b_status in ('CHECKED_IN','SCHEDULED')
      or (b_status = 'APPROVED' and (b_checked_in is not null
                                     or (upper(b_slot) > p_at
                                         and lower(b_slot) + qcu.qcu_setting_interval('no_show_grace') > p_at)))
$$;

-- Campus-wide closure (holiday/suspension) overlapping a slot, if any.
create function qcu_closure_for(p_campus uuid, p_slot tstzrange)
returns qcu.schedule_exceptions language sql stable set search_path = qcu, pg_temp as $$
  select e.* from qcu.schedule_exceptions e
   where e.kind in ('HOLIDAY','SUSPENSION') and e.revoked_at is null
     and e.exception_date between (lower(p_slot) at time zone 'Asia/Manila')::date
                              and ((upper(p_slot) - interval '1 microsecond') at time zone 'Asia/Manila')::date
     and (e.campus_id is null or e.campus_id = p_campus)
     and qcu.qcu_day_range(e.exception_date, coalesce(e.closes_from, '00:00')) && p_slot
   order by e.created_at limit 1
$$;

-- Global lock hierarchy (to prevent AB-BA deadlocks):
--   1. qcu.registrar_sync   2. qcu.user:<id>   3. qcu.room:<id> (ascending UUID)   4. row locks
create function qcu_lock_user(p_user uuid) returns void
language sql set search_path = qcu, pg_temp as
$$ select pg_advisory_xact_lock(hashtextextended('qcu.user:' || p_user::text, 0)) $$;

create function qcu_lock_room(p_room uuid) returns void
language sql set search_path = qcu, pg_temp as
$$ select pg_advisory_xact_lock(hashtextextended('qcu.room:' || p_room::text, 0)) $$;

-- Unforgeable internal context helpers: triggers only trust qcu.context when paired with
-- the secret from qcu._internal_guard (unreadable by non-owner roles).
create function qcu_trusted_context() returns text
language sql stable security definer set search_path = qcu, pg_temp as $$
  select case
    when current_setting('qcu.internal_token', true) = (select secret from qcu._internal_guard where singleton)
    then coalesce(current_setting('qcu.context', true), '')
    else ''
  end
$$;

create function qcu_set_internal_context(p_context text default '') returns void
language sql security definer set search_path = qcu, pg_temp as $$
  select set_config('qcu.context', coalesce(p_context, ''), true),
         set_config('qcu.internal_token',
                    case when coalesce(p_context, '') <> ''
                         then (select secret from qcu._internal_guard where singleton)
                         else '' end,
                    true);
$$;

create function qcu_set_actor(p_actor uuid, p_role user_role, p_context text default '') returns void
language sql security definer set search_path = qcu, pg_temp as $$
  select set_config('qcu.actor_id', coalesce(p_actor::text, ''), true),
         set_config('qcu.actor_role', coalesce(p_role::text, ''), true),
         qcu.qcu_set_internal_context(p_context);
$$;

create function qcu_clear_actor() returns void
language sql security definer set search_path = qcu, pg_temp as $$
  select set_config('qcu.actor_id', '', true),
         set_config('qcu.actor_role', '', true),
         set_config('qcu.remarks', '', true),
         qcu.qcu_set_internal_context('');
$$;

create function qcu_raise(p_code text, p_message text, p_detail text default null, p_hint text default null)
returns void language plpgsql set search_path = qcu, pg_temp as $$
begin
  raise exception using errcode = p_code, message = p_message,
                        detail = coalesce(p_detail, ''), hint = coalesce(p_hint, '');
end $$;

-- ───────────────────────────── Edge 2: who may approve ─────────────────────────────
-- DEPT_HEAD  → requests routed to their department (room's managing dept, else requester's dept)
-- DEAN       → anything routed to a department in their college, or escalated to DEAN
-- CAMPUS_ADMIN → anything on their campus (AVR, gym, special events, escalations)
-- Higher roles may act on lower-level requests. Nobody acts on their own request.
create function qcu_can_approve(p_approver uuid, b qcu.room_bookings_and_requests)
returns boolean language sql stable set search_path = qcu, pg_temp as $$
  select coalesce((
    select a.is_active and a.deleted_at is null
       and a.id <> b.requester_id
       and qcu.qcu_role_rank(a.role) >= qcu.qcu_role_rank(b.approval_level)
       and case a.role
             when 'DEPT_HEAD'    then a.department_id = b.approving_department_id
             when 'DEAN'         then a.college_id = (select d.college_id from qcu.departments d where d.id = b.approving_department_id)
             when 'CAMPUS_ADMIN' then a.campus_id = r.campus_id
             else false
           end
      from qcu.users a, qcu.rooms r
     where a.id = p_approver and r.id = b.room_id), false)
$$;

-- ───────────────────────────── State machine ─────────────────────────────

create function qcu_valid_transition(s booking_source, f request_status, t request_status)
returns boolean language sql immutable set search_path = qcu, pg_temp as $$
  select (s, f, t) in (
    ('ROOM_REQUEST','PENDING','APPROVED'), ('ROOM_REQUEST','PENDING','REJECTED'),
    ('ROOM_REQUEST','PENDING','REJECTED_CONFLICT'), ('ROOM_REQUEST','PENDING','CANCELLED'),
    ('ROOM_REQUEST','PENDING','EXPIRED'),
    ('ROOM_REQUEST','APPROVED','CHECKED_IN'), ('ROOM_REQUEST','APPROVED','NO_SHOW'),
    ('ROOM_REQUEST','APPROVED','CANCELLED'), ('ROOM_REQUEST','APPROVED','NEEDS_REASSIGNMENT'),
    ('ROOM_REQUEST','CHECKED_IN','COMPLETED'), ('ROOM_REQUEST','CHECKED_IN','NEEDS_REASSIGNMENT'),
    ('ROOM_REQUEST','NEEDS_REASSIGNMENT','APPROVED'), ('ROOM_REQUEST','NEEDS_REASSIGNMENT','CANCELLED'),
    ('ROOM_REQUEST','NEEDS_REASSIGNMENT','EXPIRED'),
    ('OFFICIAL_CLASS','SCHEDULED','CANCELLED'), ('OFFICIAL_CLASS','SCHEDULED','NEEDS_REASSIGNMENT'),
    ('OFFICIAL_CLASS','SCHEDULED','COMPLETED'), ('OFFICIAL_CLASS','CANCELLED','SCHEDULED'),
    ('OFFICIAL_CLASS','NEEDS_REASSIGNMENT','SCHEDULED'), ('OFFICIAL_CLASS','NEEDS_REASSIGNMENT','CANCELLED'),
    ('OFFICIAL_CLASS','CANCELLED','NEEDS_REASSIGNMENT'),
    ('MAINTENANCE','SCHEDULED','CANCELLED'), ('MAINTENANCE','SCHEDULED','COMPLETED'))
$$;

-- INSERT guard: requests are born PENDING in requestable rooms; classes only via registrar sync;
-- maintenance only via facilities.
create function trg_booking_insert_guard() returns trigger
language plpgsql set search_path = qcu, pg_temp as $$
declare
  v_ctx text := qcu.qcu_trusted_context();
  v_r   qcu.rooms;
begin
  if NEW.source = 'ROOM_REQUEST' then
    if NEW.status <> 'PENDING' or NEW.approver_id is not null then
      perform qcu.qcu_raise('QC403', 'REQUESTS_START_PENDING', 'Professors cannot reserve directly; a head must approve.');
    end if;
    select * into v_r from qcu.rooms where id = NEW.room_id and deleted_at is null;
    if v_r.id is null or v_r.operational_status <> 'ACTIVE' or not v_r.is_requestable then
      perform qcu.qcu_raise('QC409', 'ROOM_NOT_REQUESTABLE', 'Service, inactive, or deleted rooms cannot be requested.');
    end if;
    if v_r.requires_campus_admin_approval and NEW.approval_level <> 'CAMPUS_ADMIN' then
      perform qcu.qcu_raise('QC403', 'CAMPUS_ADMIN_APPROVAL_REQUIRED',
        format('%s (%s) requires Campus Admin approval.', v_r.room_code, v_r.room_type));
    end if;
  elsif NEW.source = 'OFFICIAL_CLASS' and v_ctx <> 'REGISTRAR_SYNC' then
    perform qcu.qcu_raise('QC403', 'OFFICIAL_SCHEDULE_PROTECTED', 'Class sessions come only from the registrar master schedule.');
  elsif NEW.source = 'MAINTENANCE' and v_ctx <> 'FACILITIES' then
    perform qcu.qcu_raise('QC403', 'MAINTENANCE_VIA_FACILITIES_ONLY', 'Use schedule_maintenance().');
  end if;
  NEW.created_at := qcu.qcu_now(); NEW.updated_at := qcu.qcu_now();
  return NEW;
end $$;

-- UPDATE guard: immutable fields, state machine, official-schedule protection, approval authority.
create function trg_booking_update_guard() returns trigger
language plpgsql set search_path = qcu, pg_temp as $$
declare
  v_ctx text := qcu.qcu_trusted_context();
  v_r   qcu.rooms;
begin
  if NEW.source <> OLD.source or NEW.requester_id <> OLD.requester_id or NEW.created_at <> OLD.created_at
     or NEW.schedule_id is distinct from OLD.schedule_id or NEW.session_date is distinct from OLD.session_date then
    perform qcu.qcu_raise('QC409', 'IMMUTABLE_FIELD', 'source, requester, schedule link and created_at never change');
  end if;
  if OLD.source = 'OFFICIAL_CLASS' then
    if not (v_ctx in ('REGISTRAR_SYNC','FACILITIES')
            or (v_ctx = 'HOUSEKEEPING' and OLD.status = 'SCHEDULED' and NEW.status = 'COMPLETED'
                and NEW.room_id is not distinct from OLD.room_id and NEW.time_slot = OLD.time_slot
                and upper(OLD.time_slot) <= qcu.qcu_now())) then
      perform qcu.qcu_raise('QC403', 'OFFICIAL_SCHEDULE_PROTECTED', 'Official class sessions cannot be edited or overwritten.',
                            'Record a schedule_exceptions row; the registrar sync applies it.');
    end if;
  end if;
  if NEW.status <> OLD.status and not qcu.qcu_valid_transition(OLD.source, OLD.status, NEW.status) then
    perform qcu.qcu_raise('QC409', format('INVALID_TRANSITION %s -> %s', OLD.status, NEW.status));
  end if;
  if OLD.source = 'ROOM_REQUEST' and (NEW.room_id is distinct from OLD.room_id or NEW.time_slot <> OLD.time_slot) then
    -- Only two edits are legal: an authorised reassign of a displaced request, or early release of a CHECKED_IN booking.
    if not ((v_ctx = 'REASSIGN' and OLD.status = 'NEEDS_REASSIGNMENT' and NEW.time_slot = OLD.time_slot)
            or (v_ctx = 'EARLY_RELEASE' and OLD.status = 'CHECKED_IN' and NEW.status = 'COMPLETED'
                and NEW.room_id = OLD.room_id and lower(NEW.time_slot) = lower(OLD.time_slot)
                and NEW.time_slot <@ OLD.time_slot)) then
      perform qcu.qcu_raise('QC409', 'REQUEST_IS_IMMUTABLE', 'Room and time of a request cannot be edited.', 'Cancel it and submit a new request.');
    end if;
  end if;
  if OLD.source = 'ROOM_REQUEST' and NEW.approving_department_id is distinct from OLD.approving_department_id
     and v_ctx <> 'REASSIGN' then
    perform qcu.qcu_raise('QC409', 'IMMUTABLE_FIELD', 'approving_department_id changes only during reassignment.');
  end if;
  if qcu.qcu_role_rank(NEW.approval_level) < qcu.qcu_role_rank(OLD.approval_level) then
    perform qcu.qcu_raise('QC409', 'APPROVAL_LEVEL_CANNOT_DECREASE');
  end if;
  if OLD.source = 'ROOM_REQUEST' and NEW.status in ('APPROVED','REJECTED') and OLD.status in ('PENDING','NEEDS_REASSIGNMENT') then
    if NEW.status = 'APPROVED' then
      select * into v_r from qcu.rooms where id = NEW.room_id and deleted_at is null;
      if v_r.id is null or v_r.operational_status <> 'ACTIVE' or not v_r.is_requestable then
        perform qcu.qcu_raise('QC409', 'ROOM_NOT_REQUESTABLE', 'Cannot approve or reassign into an inactive, deleted, or service room.');
      end if;
      if v_r.requires_campus_admin_approval and NEW.approval_level <> 'CAMPUS_ADMIN' then
        perform qcu.qcu_raise('QC403', 'CAMPUS_ADMIN_APPROVAL_REQUIRED',
          format('%s (%s) requires Campus Admin approval.', v_r.room_code, v_r.room_type));
      end if;
    end if;
    if NEW.approver_id is null or not qcu.qcu_can_approve(NEW.approver_id, NEW) then
      perform qcu.qcu_raise('QC403', 'NOT_AUTHORIZED_TO_APPROVE',
        format('Needs %s authority for this request; requester cannot self-approve.', NEW.approval_level));
    end if;
  end if;
  NEW.updated_at := qcu.qcu_now();
  return NEW;
end $$;

create trigger booking_insert_guard before insert on room_bookings_and_requests
  for each row execute function trg_booking_insert_guard();
create trigger booking_update_guard before update on room_bookings_and_requests
  for each row execute function trg_booking_update_guard();

-- ───────────────────────────── Edge 1: conflict cascade ─────────────────────────────
-- Whenever something newly claims a room (approval, class session, maintenance, reassignment),
-- every PENDING request overlapping it is auto-rejected with a clear reason.
create function trg_reject_competitors() returns trigger
language plpgsql security definer set search_path = qcu, pg_temp as $$
declare v_reason text;
begin
  if NEW.status not in ('APPROVED','CHECKED_IN','SCHEDULED') or NEW.room_id is null then return null; end if;
  if TG_OP = 'UPDATE' and OLD.status in ('APPROVED','CHECKED_IN','SCHEDULED')
     and OLD.room_id is not distinct from NEW.room_id and OLD.time_slot @> NEW.time_slot then
    return null;                                   -- nothing newly claimed
  end if;
  v_reason := case NEW.source
                when 'ROOM_REQUEST'   then 'Slot claimed by another approved request'
                when 'OFFICIAL_CLASS' then format('Slot taken by official class %s %s', NEW.title, coalesce(NEW.section, ''))
                else format('Room under maintenance: %s', NEW.title) end;
  update qcu.room_bookings_and_requests p
     set status = 'REJECTED_CONFLICT', conflict_reason = v_reason,
         conflicting_booking_id = NEW.id, decided_at = qcu.qcu_now()
   where p.status = 'PENDING' and p.room_id = NEW.room_id
     and p.time_slot && NEW.time_slot and p.id <> NEW.id;
  return null;
end $$;

create trigger booking_reject_competitors after insert or update of status, room_id, time_slot on room_bookings_and_requests
  for each row execute function trg_reject_competitors();

-- ───────────────────────────── Edge 11: audit ─────────────────────────────

create function trg_booking_audit() returns trigger
language plpgsql security definer set search_path = qcu, pg_temp as $$
declare
  v_actor uuid := nullif(current_setting('qcu.actor_id', true), '')::uuid;
  v_role  text := nullif(current_setting('qcu.actor_role', true), '');
  v_ctx   text := qcu.qcu_trusted_context();
  v_sys   boolean;
  v_action text;
begin
  if TG_OP = 'INSERT' and NEW.source = 'OFFICIAL_CLASS' then return null; end if;   -- bulk registrar import
  if TG_OP = 'UPDATE' and NEW.source = 'OFFICIAL_CLASS'
     and OLD.status = 'SCHEDULED' and NEW.status = 'COMPLETED'
     and v_ctx = 'HOUSEKEEPING' then return null; end if;                          -- routine term completion sweep
  if TG_OP = 'UPDATE' and NEW.status = OLD.status and NEW.room_id is not distinct from OLD.room_id
     and NEW.time_slot = OLD.time_slot then return null; end if;
  v_sys := NEW.status in ('REJECTED_CONFLICT','EXPIRED','NO_SHOW','NEEDS_REASSIGNMENT')
        or v_ctx in ('REGISTRAR_SYNC','HOUSEKEEPING');
  v_action := case
    when TG_OP = 'INSERT' then case NEW.source when 'ROOM_REQUEST' then 'SUBMITTED' else 'MAINTENANCE_SCHEDULED' end
    when NEW.status = OLD.status then case when NEW.room_id is distinct from OLD.room_id then 'ROOM_CHANGED' else 'TIME_CHANGED' end
    else case NEW.status
      when 'APPROVED'           then case when OLD.status = 'NEEDS_REASSIGNMENT' then 'REASSIGNED' else 'APPROVED' end
      when 'REJECTED'           then 'REJECTED'
      when 'REJECTED_CONFLICT'  then 'AUTO_REJECTED_CONFLICT'
      when 'CANCELLED'          then 'CANCELLED'
      when 'EXPIRED'            then 'EXPIRED'
      when 'NO_SHOW'            then 'NO_SHOW_RELEASED'
      when 'CHECKED_IN'         then 'CHECKED_IN'
      when 'COMPLETED'          then 'COMPLETED'
      when 'NEEDS_REASSIGNMENT' then 'FLAGGED_FOR_REASSIGNMENT'
      when 'SCHEDULED'          then 'RESTORED'
      else NEW.status::text end
  end;
  insert into qcu.approval_audit_logs (booking_id, action, from_status, to_status, actor_id, actor_role, triggered_by_id,
      remarks, conflicting_booking_id, old_room_id, new_room_id, old_time_slot, new_time_slot, approval_level)
  values (NEW.id, v_action, case when TG_OP = 'UPDATE' then OLD.status end, NEW.status,
      case when v_sys then null else v_actor end,
      (case when v_sys then 'SYSTEM' else coalesce(v_role, 'SYSTEM') end)::qcu.user_role,
      v_actor,
      case when NEW.status in ('REJECTED_CONFLICT','NEEDS_REASSIGNMENT') then NEW.conflict_reason
           when NEW.status in ('APPROVED','REJECTED') then NEW.decision_remarks
           else nullif(current_setting('qcu.remarks', true), '') end,
      NEW.conflicting_booking_id,
      case when TG_OP = 'UPDATE' then OLD.room_id end, NEW.room_id,
      case when TG_OP = 'UPDATE' then OLD.time_slot end, NEW.time_slot, NEW.approval_level);
  return null;
end $$;

create trigger booking_audit after insert or update of status, room_id, time_slot on room_bookings_and_requests
  for each row execute function trg_booking_audit();

create function trg_audit_immutable() returns trigger
language plpgsql set search_path = qcu, pg_temp as $$
begin
  perform qcu.qcu_raise('QC403', 'AUDIT_LOG_IS_IMMUTABLE', 'Audit rows can never be updated or deleted.');
  return null;
end $$;
create trigger audit_no_update before update or delete on approval_audit_logs
  for each row execute function trg_audit_immutable();
create trigger audit_no_truncate before truncate on approval_audit_logs
  for each statement execute function trg_audit_immutable();

-- ───────────────────────────── Soft deletes only ─────────────────────────────

create function trg_forbid_delete() returns trigger
language plpgsql set search_path = qcu, pg_temp as $$
begin
  perform qcu.qcu_raise('QC403', 'HARD_DELETE_FORBIDDEN',
    format('%s rows are history; set deleted_at / is_active / revoked_at or change status instead.', TG_TABLE_NAME));
  return null;
end $$;
do $$
declare t text;
begin
  foreach t in array array['campuses','buildings','rooms','users','academic_terms','recurring_class_schedules',
                           'schedule_exceptions','room_bookings_and_requests','colleges','departments',
                           'schedule_import_issues','_internal_guard'] loop
    execute format('create trigger %I before delete on qcu.%I for each row execute function qcu.trg_forbid_delete()', t || '_no_delete', t);
    execute format('create trigger %I before truncate on qcu.%I for each statement execute function qcu.trg_forbid_delete()', t || '_no_truncate', t);
  end loop;
end $$;

create function trg_touch_updated_at() returns trigger
language plpgsql set search_path = qcu, pg_temp as $$
begin NEW.updated_at := now(); return NEW; end $$;
create trigger rooms_touch before update on rooms for each row execute function trg_touch_updated_at();

-- A soft-deleted, decommissioned, under-maintenance, or newly non-requestable room:
-- serialise via room advisory lock (eliminates READ COMMITTED race with approve_room_request),
-- flag future locks, and reject pending requests.
create function trg_room_retired() returns trigger
language plpgsql security definer set search_path = qcu, pg_temp as $$
declare
  v_retired  boolean := (NEW.deleted_at is not null and OLD.deleted_at is null)
                     or (NEW.operational_status <> 'ACTIVE' and OLD.operational_status = 'ACTIVE');
  v_unreq    boolean := (not NEW.is_requestable and OLD.is_requestable);
  v_reason   text;
  v_prev_ctx text := qcu.qcu_trusted_context();
begin
  if v_retired or v_unreq then
    v_reason := case
      when v_retired then format('Room %s is no longer available', NEW.room_code)
      else format('Room %s is no longer requestable', NEW.room_code)
    end;
    perform qcu.qcu_lock_room(NEW.id);
    perform qcu.qcu_set_internal_context('FACILITIES');
    if v_retired then
      update qcu.room_bookings_and_requests set status = 'NEEDS_REASSIGNMENT', conflict_reason = v_reason
       where room_id = NEW.id and status in ('APPROVED','CHECKED_IN','SCHEDULED') and source <> 'MAINTENANCE'
         and upper(time_slot) > qcu.qcu_now();
    else
      -- Became non-requestable (e.g. converted to service room/hidden): displace future ROOM_REQUEST locks
      update qcu.room_bookings_and_requests set status = 'NEEDS_REASSIGNMENT', conflict_reason = v_reason
       where room_id = NEW.id and source = 'ROOM_REQUEST' and status in ('APPROVED','CHECKED_IN')
         and upper(time_slot) > qcu.qcu_now();
    end if;
    update qcu.room_bookings_and_requests set status = 'REJECTED_CONFLICT', conflict_reason = v_reason,
           decided_at = qcu.qcu_now()
     where room_id = NEW.id and status = 'PENDING';
    perform qcu.qcu_set_internal_context(v_prev_ctx);
  end if;
  return null;
end $$;
create trigger rooms_retired after update of deleted_at, operational_status, is_requestable on rooms
  for each row execute function trg_room_retired();

-- ───────────────────────────── Edge 3 + 6: registrar sync ─────────────────────────────
-- Turns the recurring master schedule + one-day exceptions into dated class sessions.
-- Idempotent. Never edits the master rows. Never rewrites sessions that already ended.
-- Classes outrank requests: an approved request in the way is flagged NEEDS_REASSIGNMENT,
-- inside the same subtransaction as the class write so a failed class never displaces anyone.
create function sync_class_sessions(p_from date, p_to date, p_schedule uuid default null, p_campus uuid default null)
returns int language plpgsql security definer set search_path = qcu, pg_temp as $$
declare
  s           qcu.recurring_class_schedules;
  d           date;
  v_room      uuid; v_t1 time; v_t2 time;
  v_room_rec  record;
  v_status    qcu.request_status; v_reason text; v_slot tstzrange;
  v_ex        qcu.schedule_exceptions; v_close qcu.schedule_exceptions;
  v_cur       record;
  v_now       timestamptz := qcu.qcu_now();
  v_prev_ctx  text := qcu.qcu_trusted_context();
  v_lock_room uuid;
  n           int := 0;
begin
  if p_from is null or p_to is null or p_to < p_from then
    perform qcu.qcu_raise('QC422', 'INVALID_DATE_RANGE', 'p_to must be on or after p_from.');
  end if;

  perform pg_advisory_xact_lock(hashtextextended('qcu.registrar_sync', 0));
  perform qcu.qcu_set_internal_context('REGISTRAR_SYNC');

  -- Acquire room advisory locks upfront in deterministic ascending UUID order to avoid AB-BA deadlocks.
  for v_lock_room in
    select distinct rid from (
      select sc.room_id as rid
        from qcu.recurring_class_schedules sc
       where (p_schedule is null or sc.id = p_schedule)
         and (p_campus is null or sc.campus_id = p_campus)
         and sc.starts_on <= p_to and sc.ends_on >= p_from
         and sc.room_id is not null
      union
      select ex.new_room_id as rid
        from qcu.schedule_exceptions ex
        join qcu.recurring_class_schedules sc on sc.id = ex.schedule_id
       where ex.new_room_id is not null and ex.revoked_at is null
         and ex.exception_date between p_from and p_to
         and (p_schedule is null or sc.id = p_schedule)
         and (p_campus is null or sc.campus_id = p_campus)
    ) rooms_to_lock
    order by rid
  loop
    perform qcu.qcu_lock_room(v_lock_room);
  end loop;

  for s in select * from qcu.recurring_class_schedules
            where (p_schedule is null or id = p_schedule)
              and (p_campus is null or campus_id = p_campus)
              and starts_on <= p_to and ends_on >= p_from
            order by id loop
    -- Only iterate dates matching s.days OR dates where an existing session must be reconciled.
    for d in
      select distinct dt from (
        select g::date as dt
          from generate_series(greatest(s.starts_on, p_from), least(s.ends_on, p_to), interval '1 day') g
         where s.is_active and s.deleted_at is null and extract(dow from g)::smallint = any (s.days)
        union
        select b.session_date as dt
          from qcu.room_bookings_and_requests b
         where b.source = 'OFFICIAL_CLASS' and b.schedule_id = s.id
           and b.session_date between p_from and p_to
      ) target_dates
      order by dt
    loop
      select b.id, b.status, b.room_id, b.time_slot into v_cur
        from qcu.room_bookings_and_requests b
       where b.source = 'OFFICIAL_CLASS' and b.schedule_id = s.id and b.session_date = d;
      if v_cur.id is not null and upper(v_cur.time_slot) <= v_now then continue; end if;   -- history is frozen

      if not s.is_active or s.deleted_at is not null or not (extract(dow from d)::smallint = any (s.days))
         or d < s.starts_on or d > s.ends_on then
        -- schedule removed / day dropped / window shrunk: cancel the future meeting if it exists
        if v_cur.id is not null and v_cur.status <> 'CANCELLED' then
          update qcu.room_bookings_and_requests set status = 'CANCELLED', conflict_reason = 'Removed from master schedule'
           where id = v_cur.id;
          n := n + 1;
        end if;
        continue;
      end if;

      v_room := s.room_id; v_t1 := s.start_time; v_t2 := s.end_time; v_status := 'SCHEDULED'; v_reason := null;
      select * into v_ex from qcu.schedule_exceptions
       where schedule_id = s.id and exception_date = d and revoked_at is null;
      if v_ex.id is not null then
        case v_ex.kind
          when 'CLASS_CANCELLED'   then v_status := 'CANCELLED'; v_reason := 'Class cancelled: ' || v_ex.reason;
          when 'ROOM_REASSIGNMENT' then v_room := v_ex.new_room_id;
          when 'TIME_CHANGE'       then v_t1 := v_ex.new_start_time; v_t2 := v_ex.new_end_time;
                                        v_room := coalesce(v_ex.new_room_id, v_room);
          else null;
        end case;
      end if;
      v_slot := qcu.qcu_slot(d, v_t1, v_t2);
      v_close := qcu.qcu_closure_for(s.campus_id, v_slot);
      if v_close.id is not null then
        v_status := 'CANCELLED'; v_reason := format('%s: %s', v_close.kind, v_close.reason);
      end if;

      -- Do not schedule a class into a deleted, decommissioned, or under-maintenance room.
      if v_status = 'SCHEDULED' and v_room is not null then
        select r.deleted_at, r.operational_status, r.room_code into v_room_rec
          from qcu.rooms r where r.id = v_room;
        if v_room_rec.deleted_at is not null or v_room_rec.operational_status <> 'ACTIVE' then
          v_status := 'NEEDS_REASSIGNMENT';
          v_reason := format('Room %s is unavailable (%s)', v_room_rec.room_code,
                             case when v_room_rec.deleted_at is not null then 'DELETED' else v_room_rec.operational_status::text end);
          insert into qcu.schedule_import_issues (schedule_id, session_date, room_id, issue)
          values (s.id, d, v_room, format('%s %s assigned to unavailable room %s', s.subject_code, s.section, v_room_rec.room_code))
          on conflict do nothing;
        end if;
      end if;

      -- Fast path: skip if an existing session already matches the desired state exactly.
      if v_cur.id is not null
         and v_cur.status is not distinct from v_status
         and v_cur.room_id is not distinct from v_room
         and v_cur.time_slot = v_slot then
        continue;
      end if;

      -- Put request displacement INSIDE the subtransaction so if the class hits exclusion_violation
      -- (another class or maintenance holds the room), the approved request is NOT falsely displaced!
      begin
        if v_status = 'SCHEDULED' and v_room is not null then
          update qcu.room_bookings_and_requests b
             set status = 'NO_SHOW', released_at = v_now
           where b.source = 'ROOM_REQUEST' and b.room_id = v_room and b.time_slot && v_slot
             and b.status = 'APPROVED' and b.checked_in_at is null
             and not qcu.qcu_is_live_lock(b.status, b.time_slot, b.checked_in_at, v_now);
          update qcu.room_bookings_and_requests b
             set status = 'NEEDS_REASSIGNMENT',
                 conflict_reason = format('Displaced by official class %s %s', s.subject_code, s.section)
           where b.source = 'ROOM_REQUEST' and b.room_id = v_room and b.time_slot && v_slot
             and b.status in ('APPROVED','CHECKED_IN');
        end if;

        if v_cur.id is null then
          insert into qcu.room_bookings_and_requests (source, status, room_id, time_slot, schedule_id, session_date,
                 requester_id, title, section, conflict_reason)
          values ('OFFICIAL_CLASS', v_status, v_room, v_slot, s.id, d, s.professor_id,
                  s.subject_code || ' – ' || s.subject_title, s.section, v_reason);
          n := n + 1;
        else
          update qcu.room_bookings_and_requests
             set status = v_status, room_id = v_room, time_slot = v_slot, conflict_reason = v_reason
           where id = v_cur.id;
          n := n + 1;
        end if;
      exception when exclusion_violation then
        -- Another official class or a maintenance window holds that room: registrar data problem.
        insert into qcu.schedule_import_issues (schedule_id, session_date, room_id, issue)
        values (s.id, d, v_room, format('%s %s overlaps another class or maintenance in this room', s.subject_code, s.section))
        on conflict do nothing;
        if v_cur.id is null then
          insert into qcu.room_bookings_and_requests (source, status, room_id, time_slot, schedule_id, session_date,
                 requester_id, title, section, conflict_reason)
          values ('OFFICIAL_CLASS', 'NEEDS_REASSIGNMENT', v_room, v_slot, s.id, d, s.professor_id,
                  s.subject_code || ' – ' || s.subject_title, s.section, 'Room double-assigned in master schedule');
        elsif v_cur.status <> 'NEEDS_REASSIGNMENT' or v_cur.room_id is distinct from v_room or v_cur.time_slot <> v_slot then
          update qcu.room_bookings_and_requests
             set status = 'NEEDS_REASSIGNMENT', room_id = v_room, time_slot = v_slot,
                 conflict_reason = 'Room double-assigned in master schedule'
           where id = v_cur.id;
        end if;
      end;
    end loop;
  end loop;
  perform qcu.qcu_set_internal_context(v_prev_ctx);
  return n;
end $$;

-- Master schedule changes re-sync their own sessions.
create function trg_schedule_changed() returns trigger
language plpgsql security definer set search_path = qcu, pg_temp as $$
begin
  perform qcu.sync_class_sessions(least(NEW.starts_on, coalesce(OLD.starts_on, NEW.starts_on)),
                                  greatest(NEW.ends_on, coalesce(OLD.ends_on, NEW.ends_on)), NEW.id);
  return null;
end $$;
create trigger schedule_changed after insert or update on recurring_class_schedules
  for each row execute function trg_schedule_changed();

-- Guard schedule_exceptions: validate target room on INSERT, and allow only revocation on UPDATE.
create function trg_exception_guard() returns trigger
language plpgsql set search_path = qcu, pg_temp as $$
declare
  v_sched_campus uuid;
  v_room         qcu.rooms;
begin
  if TG_OP = 'UPDATE' then
    if NEW.kind <> OLD.kind or NEW.exception_date <> OLD.exception_date
       or NEW.campus_id is distinct from OLD.campus_id
       or NEW.schedule_id is distinct from OLD.schedule_id
       or NEW.new_room_id is distinct from OLD.new_room_id
       or NEW.new_start_time is distinct from OLD.new_start_time
       or NEW.new_end_time is distinct from OLD.new_end_time
       or NEW.closes_from is distinct from OLD.closes_from then
      perform qcu.qcu_raise('QC409', 'EXCEPTION_IS_IMMUTABLE',
        'Revoke an exception and create a new one rather than editing its scope or date.');
    end if;
  end if;
  if NEW.new_room_id is not null and NEW.revoked_at is null then
    select campus_id into v_sched_campus from qcu.recurring_class_schedules where id = NEW.schedule_id;
    select * into v_room from qcu.rooms where id = NEW.new_room_id and deleted_at is null;
    if v_room.id is null or v_room.operational_status = 'DECOMMISSIONED' then
      perform qcu.qcu_raise('QC409', 'ROOM_NOT_AVAILABLE', 'Exception target room is deleted or decommissioned.');
    end if;
    if v_room.room_type in ('OFFICE','LIBRARY','CLINIC','FACULTY_ROOM','CAFE') then
      perform qcu.qcu_raise('QC409', 'ROOM_NOT_REQUESTABLE', 'Classes cannot be reassigned into a service room.');
    end if;
    if v_sched_campus is not null and v_room.campus_id <> v_sched_campus then
      perform qcu.qcu_raise('QC422', 'CROSS_CAMPUS_REASSIGNMENT', 'Exception target room must be on the same campus as the schedule.');
    end if;
  end if;
  return NEW;
end $$;
create trigger exception_guard before insert or update on schedule_exceptions
  for each row execute function trg_exception_guard();

-- Closures (holiday / suspension): lock affected rooms in deterministic order, flag future
-- approved requests, and reject pending ones.
create function apply_campus_closure(e qcu.schedule_exceptions) returns void
language plpgsql security definer set search_path = qcu, pg_temp as $$
declare
  v_slot     tstzrange := qcu.qcu_day_range(e.exception_date, coalesce(e.closes_from, '00:00'));
  v_reason   text := format('Campus closed (%s): %s', e.kind, e.reason);
  v_now      timestamptz := qcu.qcu_now();
  v_prev_ctx text := qcu.qcu_trusted_context();
  v_prev_act text := coalesce(current_setting('qcu.actor_id', true), '');
  v_prev_rol text := coalesce(current_setting('qcu.actor_role', true), '');
  v_actor_r  qcu.user_role;
  v_rid      uuid;
begin
  select role into v_actor_r from qcu.users where id = e.created_by;
  perform qcu.qcu_set_actor(e.created_by, coalesce(v_actor_r, 'REGISTRAR'), 'REGISTRAR_SYNC');

  -- Lock every affected room in ascending UUID order so approve_room_request cannot race past the closure.
  for v_rid in
    select r.id from qcu.rooms r
     where r.deleted_at is null and (e.campus_id is null or r.campus_id = e.campus_id)
     order by r.id
  loop
    perform qcu.qcu_lock_room(v_rid);
  end loop;

  update qcu.room_bookings_and_requests b set status = 'NEEDS_REASSIGNMENT', conflict_reason = v_reason
    from qcu.rooms r
   where r.id = b.room_id and (e.campus_id is null or r.campus_id = e.campus_id)
     and b.source = 'ROOM_REQUEST' and b.status in ('APPROVED','CHECKED_IN')
     and b.time_slot && v_slot and upper(b.time_slot) > v_now;
  update qcu.room_bookings_and_requests b set status = 'REJECTED_CONFLICT', conflict_reason = v_reason, decided_at = v_now
    from qcu.rooms r
   where r.id = b.room_id and (e.campus_id is null or r.campus_id = e.campus_id)
     and b.status = 'PENDING' and b.time_slot && v_slot;

  perform set_config('qcu.actor_id', v_prev_act, true),
          set_config('qcu.actor_role', v_prev_rol, true),
          qcu.qcu_set_internal_context(v_prev_ctx);
end $$;

create function trg_exception_changed() returns trigger
language plpgsql security definer set search_path = qcu, pg_temp as $$
begin
  if NEW.kind in ('HOLIDAY','SUSPENSION') then
    if NEW.revoked_at is null then perform qcu.apply_campus_closure(NEW); end if;
    perform qcu.sync_class_sessions(NEW.exception_date, NEW.exception_date, null, NEW.campus_id);
  else
    perform qcu.sync_class_sessions(NEW.exception_date, NEW.exception_date, NEW.schedule_id);
  end if;
  return null;
end $$;
create trigger exception_changed after insert or update on schedule_exceptions
  for each row execute function trg_exception_changed();

-- ───────────────────────────── Request workflow ─────────────────────────────

-- Professors (and heads, for their own events) SUBMIT; they can never reserve.
create function submit_room_request(
  p_requester uuid, p_room uuid, p_start timestamptz, p_end timestamptz,
  p_purpose request_purpose, p_title text, p_attendees int,
  p_equipment text[] default '{}', p_special_event boolean default false, p_remarks text default null)
returns uuid language plpgsql security definer set search_path = qcu, pg_temp as $$
declare
  u qcu.users; r qcu.rooms; v_now timestamptz := qcu.qcu_now(); v_slot tstzrange;
  v_dept uuid; v_level qcu.user_role; v_id uuid; v_close qcu.schedule_exceptions; v_block record; v_open int;
  v_bldg_ok boolean;
begin
  if p_start is null or p_end is null or p_end <= p_start then
    perform qcu.qcu_raise('QC422', 'INVALID_TIME_RANGE', 'End time must be after start time (zero-length and inverted ranges are rejected).');
  end if;
  v_slot := tstzrange(p_start, p_end, '[)');
  select * into u from qcu.users where id = p_requester and is_active and deleted_at is null;
  if u.id is null then perform qcu.qcu_raise('QC403', 'REQUESTER_NOT_ACTIVE'); end if;
  if u.role not in ('PROFESSOR','DEPT_HEAD','DEAN','CAMPUS_ADMIN') then
    perform qcu.qcu_raise('QC403', 'ROLE_CANNOT_REQUEST', format('%s accounts cannot request rooms.', u.role));
  end if;
  if coalesce(trim(p_title), '') = '' then perform qcu.qcu_raise('QC422', 'TITLE_REQUIRED'); end if;
  if p_attendees is null or p_attendees < 1 then perform qcu.qcu_raise('QC422', 'INVALID_ATTENDEES'); end if;
  if p_start < v_now + qcu.qcu_setting_interval('min_lead_time') then
    perform qcu.qcu_raise('QC422', 'TOO_SOON_OR_PAST', format('Requests must start at least %s from now.', qcu.qcu_setting('min_lead_time')));
  end if;
  if p_start > v_now + qcu.qcu_setting_interval('max_advance') then
    perform qcu.qcu_raise('QC422', 'TOO_FAR_AHEAD', format('Requests open %s ahead.', qcu.qcu_setting('max_advance')));
  end if;
  if not p_special_event and not qcu.qcu_within_hours(v_slot) then
    perform qcu.qcu_raise('QC422', 'OUTSIDE_OPERATING_HOURS', 'QCU rooms are open 06:00–21:00 PHT, same day.',
                          'Mark it as a special event; it will route to the Campus Admin.');
  end if;

  -- Serialise per-user quota and per-room checks (strict lock order: user -> room).
  perform qcu.qcu_lock_user(p_requester);
  perform qcu.qcu_lock_room(p_room);

  select rm.* into r from qcu.rooms rm where rm.id = p_room and rm.deleted_at is null;
  if r.id is null then perform qcu.qcu_raise('QC404', 'ROOM_NOT_FOUND'); end if;
  select (bd.deleted_at is null and bd.is_active and c.deleted_at is null and c.is_active) into v_bldg_ok
    from qcu.buildings bd join qcu.campuses c on c.id = bd.campus_id
   where bd.id = r.building_id;
  if not coalesce(v_bldg_ok, false) or r.operational_status <> 'ACTIVE' or not r.is_requestable then
    perform qcu.qcu_raise('QC409', 'ROOM_NOT_REQUESTABLE', format('%s is %s.', r.room_code, r.operational_status));
  end if;
  if r.capacity < p_attendees then
    perform qcu.qcu_raise('QC422', 'ROOM_TOO_SMALL', format('%s seats %s; you need %s.', r.room_code, r.capacity, p_attendees));
  end if;
  if not (r.equipment @> coalesce(p_equipment, '{}')) or (r.broken_equipment && coalesce(p_equipment, '{}')) then
    perform qcu.qcu_raise('QC422', 'EQUIPMENT_UNAVAILABLE', format('%s lacks working: %s', r.room_code,
      array_to_string(array(select x from unnest(p_equipment) x where not x = any (r.equipment) or x = any (r.broken_equipment)), ', ')));
  end if;
  v_close := qcu.qcu_closure_for(r.campus_id, v_slot);
  if v_close.id is not null then
    perform qcu.qcu_raise('QC409', 'CAMPUS_CLOSED', format('%s: %s', v_close.kind, v_close.reason));
  end if;
  select b.source, b.title, b.status into v_block from qcu.room_bookings_and_requests b
   where b.room_id = p_room and b.time_slot && v_slot and b.status in ('APPROVED','CHECKED_IN','SCHEDULED')
     and qcu.qcu_is_live_lock(b.status, b.time_slot, b.checked_in_at, v_now)
   order by lower(b.time_slot) limit 1;
  if v_block.source is not null then
    perform qcu.qcu_raise('QC409', 'ROOM_NOT_AVAILABLE', format('%s is already held by %s: %s', r.room_code, v_block.source, v_block.title));
  end if;
  select count(*) into v_open from qcu.room_bookings_and_requests
   where requester_id = p_requester and status = 'PENDING' and lower(time_slot) > v_now;
  if v_open >= qcu.qcu_setting('max_pending_per_user')::int then
    perform qcu.qcu_raise('QC429', 'TOO_MANY_PENDING_REQUESTS');
  end if;

  -- Routing: the room's owning department decides; otherwise the requester's own department.
  v_dept := coalesce(r.managing_department_id, u.department_id);
  v_level := case
    when r.requires_campus_admin_approval or p_special_event then 'CAMPUS_ADMIN'
    when u.role in ('DEAN','CAMPUS_ADMIN') or v_dept is null  then 'CAMPUS_ADMIN'
    when u.role = 'DEPT_HEAD' and u.department_id = v_dept    then 'DEAN'      -- a head never approves themself
    else 'DEPT_HEAD' end;

  perform qcu.qcu_set_actor(p_requester, u.role);
  perform set_config('qcu.remarks', coalesce(p_remarks, ''), true);
  begin
    insert into qcu.room_bookings_and_requests (source, status, room_id, time_slot, requester_id, purpose, title,
           expected_attendees, required_equipment, is_special_event, approval_level, approving_department_id)
    values ('ROOM_REQUEST', 'PENDING', p_room, v_slot, p_requester, p_purpose, trim(p_title),
            p_attendees, coalesce(p_equipment, '{}'), p_special_event, v_level, v_dept)
    returning id into v_id;
  exception when exclusion_violation then
    perform qcu.qcu_clear_actor();
    perform qcu.qcu_raise('QC409', 'DUPLICATE_PENDING_REQUEST', 'You already have a pending request for this room and time.');
  end;
  perform qcu.qcu_clear_actor();
  return v_id;
end $$;

-- Deliverable 3: head approval with race handling and competitor cascade.
create function approve_room_request(p_request_id uuid, p_approver_id uuid, p_remarks text default null)
returns table (request_id uuid, final_status request_status, message text, auto_rejected_count int)
language plpgsql security definer set search_path = qcu, pg_temp as $$
declare
  v_room uuid; b qcu.room_bookings_and_requests; a qcu.users; r qcu.rooms;
  v_now timestamptz := qcu.qcu_now();
  v_close qcu.schedule_exceptions; v_blk record; v_n int; v_bldg_ok boolean;
begin
  select room_id into v_room from qcu.room_bookings_and_requests where id = p_request_id and source = 'ROOM_REQUEST';
  if v_room is null then perform qcu.qcu_raise('QC404', 'REQUEST_NOT_FOUND'); end if;
  select * into a from qcu.users where id = p_approver_id and is_active and deleted_at is null;
  if a.id is null then perform qcu.qcu_raise('QC403', 'APPROVER_NOT_FOUND'); end if;

  -- 1. One decision per room at a time. A competing approver waits here, then sees the outcome.
  perform qcu.qcu_lock_room(v_room);
  select * into b from qcu.room_bookings_and_requests where id = p_request_id for update;

  -- 2. Authority BEFORE any mutation or status disclosure (also enforced by the update trigger).
  if not qcu.qcu_can_approve(p_approver_id, b) then
    perform qcu.qcu_raise('QC403', 'NOT_AUTHORIZED_TO_APPROVE',
      format('%s (%s) cannot approve a %s-level request routed to this department%s.', a.full_name, a.role, b.approval_level,
             case when a.id = b.requester_id then ' — it is their own request' else '' end));
  end if;

  perform qcu.qcu_set_actor(p_approver_id, a.role, 'APPROVAL');
  if b.status <> 'PENDING' then
    perform qcu.qcu_clear_actor();
    return query select b.id, b.status,
      format('Request is no longer pending (%s)%s', b.status, coalesce(': ' || b.conflict_reason, '')), 0;
    return;
  end if;
  if lower(b.time_slot) <= v_now then                          -- edge 8: too late to approve
    update qcu.room_bookings_and_requests set status = 'EXPIRED', decided_at = v_now where id = b.id;
    perform qcu.qcu_clear_actor();
    return query select b.id, 'EXPIRED'::qcu.request_status, 'Start time already passed; request expired.', 0;
    return;
  end if;

  -- Verify room is still active, requestable, and in an active building/campus.
  select rm.* into r from qcu.rooms rm where rm.id = b.room_id and rm.deleted_at is null;
  select (bd.deleted_at is null and bd.is_active and c.deleted_at is null and c.is_active) into v_bldg_ok
    from qcu.buildings bd join qcu.campuses c on c.id = bd.campus_id
   where bd.id = r.building_id;
  if r.id is null or not coalesce(v_bldg_ok, false) or r.operational_status <> 'ACTIVE' or not r.is_requestable then
    update qcu.room_bookings_and_requests
       set status = 'REJECTED_CONFLICT', decided_at = v_now,
           conflict_reason = 'Room is no longer available or requestable'
     where id = b.id;
    perform qcu.qcu_clear_actor();
    return query select b.id, 'REJECTED_CONFLICT'::qcu.request_status, 'Room is no longer available or requestable', 0;
    return;
  end if;

  perform qcu.release_stale_bookings(v_room);                  -- dead holds must not block a live approval

  v_close := qcu.qcu_closure_for(r.campus_id, b.time_slot);
  if v_close.id is not null then
    update qcu.room_bookings_and_requests set status = 'REJECTED_CONFLICT', decided_at = v_now,
           conflict_reason = format('Campus closed (%s): %s', v_close.kind, v_close.reason) where id = b.id;
    perform qcu.qcu_clear_actor();
    return query select b.id, 'REJECTED_CONFLICT'::qcu.request_status, format('Campus closed: %s', v_close.reason), 0;
    return;
  end if;

  -- 3. Approve. The EXCLUDE constraint is the final arbiter; 23P01 means someone got there first.
  begin
    update qcu.room_bookings_and_requests
       set status = 'APPROVED', approver_id = p_approver_id, decided_at = v_now, decision_remarks = p_remarks
     where id = b.id;
  exception when exclusion_violation then
    select o.id, o.source, o.title into v_blk from qcu.room_bookings_and_requests o
     where o.room_id = b.room_id and o.time_slot && b.time_slot and o.id <> b.id
       and o.status in ('APPROVED','CHECKED_IN','SCHEDULED')
     order by (o.source = 'OFFICIAL_CLASS') desc, o.decided_at limit 1;
    update qcu.room_bookings_and_requests
       set status = 'REJECTED_CONFLICT', decided_at = v_now, conflicting_booking_id = v_blk.id,
           conflict_reason = case v_blk.source
             when 'OFFICIAL_CLASS' then format('Slot taken by official class %s', v_blk.title)
             when 'MAINTENANCE'    then format('Room under maintenance: %s', v_blk.title)
             else 'Slot claimed by another approved request' end
     where id = b.id;
    perform qcu.qcu_clear_actor();
    return query select b.id, 'REJECTED_CONFLICT'::qcu.request_status,
      (select conflict_reason from qcu.room_bookings_and_requests where id = b.id), 0;
    return;
  end;
  select count(*) into v_n from qcu.room_bookings_and_requests
   where conflicting_booking_id = b.id and status = 'REJECTED_CONFLICT';
  perform qcu.qcu_clear_actor();
  return query select b.id, 'APPROVED'::qcu.request_status,
    format('Approved by %s. %s competing pending request(s) auto-rejected.', a.full_name, v_n), v_n;
end $$;

create function reject_room_request(p_request_id uuid, p_approver_id uuid, p_reason text)
returns request_status language plpgsql security definer set search_path = qcu, pg_temp as $$
declare
  v_room uuid; b qcu.room_bookings_and_requests; a qcu.users; v_now timestamptz := qcu.qcu_now();
begin
  if coalesce(trim(p_reason), '') = '' then perform qcu.qcu_raise('QC422', 'REJECTION_REASON_REQUIRED'); end if;
  select room_id into v_room from qcu.room_bookings_and_requests where id = p_request_id and source = 'ROOM_REQUEST';
  if v_room is null then perform qcu.qcu_raise('QC404', 'REQUEST_NOT_FOUND'); end if;
  select * into a from qcu.users where id = p_approver_id and is_active and deleted_at is null;
  if a.id is null then perform qcu.qcu_raise('QC403', 'APPROVER_NOT_FOUND'); end if;

  perform qcu.qcu_lock_room(v_room);
  select * into b from qcu.room_bookings_and_requests where id = p_request_id and source = 'ROOM_REQUEST' for update;
  if not qcu.qcu_can_approve(p_approver_id, b) then
    perform qcu.qcu_raise('QC403', 'NOT_AUTHORIZED_TO_APPROVE',
      format('%s (%s) cannot reject a %s-level request routed to this department.', a.full_name, a.role, b.approval_level));
  end if;
  if b.status <> 'PENDING' then perform qcu.qcu_raise('QC409', 'REQUEST_NOT_PENDING', b.status::text); end if;

  perform qcu.qcu_set_actor(p_approver_id, a.role, 'APPROVAL');
  if lower(b.time_slot) <= v_now then
    update qcu.room_bookings_and_requests set status = 'EXPIRED', decided_at = v_now where id = b.id;
    perform qcu.qcu_clear_actor();
    return 'EXPIRED';
  end if;
  update qcu.room_bookings_and_requests
     set status = 'REJECTED', approver_id = p_approver_id, decided_at = v_now, decision_remarks = trim(p_reason)
   where id = b.id;
  perform qcu.qcu_clear_actor();
  return 'REJECTED';
end $$;

-- Requester withdraws (pending), cancels (approved, not checked in) or releases early (checked in).
create function cancel_room_request(p_request_id uuid, p_actor_id uuid, p_reason text default null)
returns request_status language plpgsql security definer set search_path = qcu, pg_temp as $$
declare
  v_room uuid; b qcu.room_bookings_and_requests; a qcu.users;
  v_now timestamptz := qcu.qcu_now(); v_end timestamptz; v_status qcu.request_status;
begin
  select * into a from qcu.users where id = p_actor_id and is_active and deleted_at is null;
  select room_id into v_room from qcu.room_bookings_and_requests where id = p_request_id and source = 'ROOM_REQUEST';
  if v_room is null then perform qcu.qcu_raise('QC404', 'REQUEST_NOT_FOUND'); end if;

  perform qcu.qcu_lock_room(v_room);
  select * into b from qcu.room_bookings_and_requests where id = p_request_id and source = 'ROOM_REQUEST' for update;
  if b.id is null then perform qcu.qcu_raise('QC404', 'REQUEST_NOT_FOUND'); end if;
  if a.id is null or (a.id <> b.requester_id and not qcu.qcu_can_approve(a.id, b)) then
    perform qcu.qcu_raise('QC403', 'NOT_YOUR_REQUEST');
  end if;

  perform qcu.qcu_set_actor(a.id, a.role);
  perform set_config('qcu.remarks', coalesce(p_reason, ''), true);
  if b.status in ('PENDING','NEEDS_REASSIGNMENT') then
    update qcu.room_bookings_and_requests set status = 'CANCELLED' where id = b.id;
  elsif b.status = 'APPROVED' then
    if not qcu.qcu_is_live_lock(b.status, b.time_slot, b.checked_in_at, v_now) then
      update qcu.room_bookings_and_requests set status = 'NO_SHOW', released_at = v_now where id = b.id;
    else
      update qcu.room_bookings_and_requests set status = 'CANCELLED', released_at = v_now where id = b.id;
    end if;
  elsif b.status = 'CHECKED_IN' and upper(b.time_slot) > v_now then
    -- Edge 9 (early release): keep the used part, free the rest, rounded up to 5 minutes.
    v_end := least(upper(b.time_slot),
                   greatest(lower(b.time_slot) + interval '5 minutes',
                            to_timestamp(ceil(extract(epoch from v_now) / 300) * 300)));
    perform qcu.qcu_set_actor(a.id, a.role, 'EARLY_RELEASE');
    update qcu.room_bookings_and_requests
       set status = 'COMPLETED', released_at = v_now, time_slot = tstzrange(lower(b.time_slot), v_end, '[)')
     where id = b.id;
  else
    perform qcu.qcu_clear_actor();
    perform qcu.qcu_raise('QC409', 'NOTHING_TO_CANCEL', b.status::text);
  end if;
  select status into v_status from qcu.room_bookings_and_requests where id = b.id;
  perform qcu.qcu_clear_actor();
  return v_status;
end $$;

create function check_in_reservation(p_request_id uuid, p_actor_id uuid)
returns request_status language plpgsql security definer set search_path = qcu, pg_temp as $$
declare
  v_room uuid; b qcu.room_bookings_and_requests; v_now timestamptz := qcu.qcu_now(); a qcu.users;
begin
  select room_id into v_room from qcu.room_bookings_and_requests where id = p_request_id and source = 'ROOM_REQUEST';
  if v_room is null then perform qcu.qcu_raise('QC404', 'REQUEST_NOT_FOUND'); end if;
  select * into a from qcu.users where id = p_actor_id and is_active and deleted_at is null;
  if a.id is null then perform qcu.qcu_raise('QC403', 'USER_NOT_ACTIVE'); end if;

  perform qcu.qcu_lock_room(v_room);
  select * into b from qcu.room_bookings_and_requests where id = p_request_id and source = 'ROOM_REQUEST' for update;
  if b.id is null then perform qcu.qcu_raise('QC404', 'REQUEST_NOT_FOUND'); end if;
  if p_actor_id <> b.requester_id then perform qcu.qcu_raise('QC403', 'NOT_YOUR_REQUEST'); end if;
  if b.status = 'CHECKED_IN' then return b.status; end if;
  if b.status <> 'APPROVED' then perform qcu.qcu_raise('QC409', 'NOT_APPROVED', b.status::text); end if;
  if v_now < lower(b.time_slot) - qcu.qcu_setting_interval('checkin_opens_before') then
    perform qcu.qcu_raise('QC409', 'CHECKIN_TOO_EARLY');
  end if;
  perform qcu.qcu_set_actor(a.id, a.role);
  if not qcu.qcu_is_live_lock(b.status, b.time_slot, b.checked_in_at, v_now) then
    update qcu.room_bookings_and_requests set status = 'NO_SHOW', released_at = v_now where id = b.id;
    perform qcu.qcu_clear_actor();
    return 'NO_SHOW';
  end if;
  update qcu.room_bookings_and_requests set status = 'CHECKED_IN', checked_in_at = v_now where id = b.id;
  perform qcu.qcu_clear_actor();
  return 'CHECKED_IN';
end $$;

-- Re-house a displaced request (maintenance / closure / class priority). Needs approval authority
-- for the destination room (cannot bypass service-room rules, AVR/GYM/MULTIPURPOSE admin approval,
-- managing department ownership, or campus closures).
create function reassign_room_request(p_request_id uuid, p_new_room uuid, p_actor_id uuid, p_remarks text default null)
returns request_status language plpgsql security definer set search_path = qcu, pg_temp as $$
declare
  b qcu.room_bookings_and_requests; a qcu.users; u qcu.users; r qcu.rooms;
  v_now timestamptz := qcu.qcu_now();
  v_close qcu.schedule_exceptions;
  v_bldg_ok boolean;
  v_new_dept uuid;
  v_req_level qcu.user_role;
  v_final_level qcu.user_role;
  v_check qcu.room_bookings_and_requests;
begin
  select * into a from qcu.users where id = p_actor_id and is_active and deleted_at is null;
  if a.id is null then perform qcu.qcu_raise('QC403', 'APPROVER_NOT_FOUND'); end if;

  select * into r from qcu.rooms where id = p_new_room and deleted_at is null;
  if r.id is null then perform qcu.qcu_raise('QC404', 'ROOM_NOT_FOUND'); end if;
  select (bd.deleted_at is null and bd.is_active and c.deleted_at is null and c.is_active) into v_bldg_ok
    from qcu.buildings bd join qcu.campuses c on c.id = bd.campus_id
   where bd.id = r.building_id;
  if not coalesce(v_bldg_ok, false) or r.operational_status <> 'ACTIVE' or not r.is_requestable then
    perform qcu.qcu_raise('QC409', 'ROOM_NOT_REQUESTABLE', format('%s cannot be booked or assigned to requests.', r.room_code));
  end if;

  perform qcu.qcu_lock_room(p_new_room);
  select * into b from qcu.room_bookings_and_requests where id = p_request_id and source = 'ROOM_REQUEST' for update;
  if b.id is null then perform qcu.qcu_raise('QC404', 'REQUEST_NOT_FOUND'); end if;
  if b.status is distinct from 'NEEDS_REASSIGNMENT' then perform qcu.qcu_raise('QC409', 'NOT_AWAITING_REASSIGNMENT'); end if;
  if upper(b.time_slot) <= v_now
     or (b.checked_in_at is null and lower(b.time_slot) + qcu.qcu_setting_interval('no_show_grace') <= v_now) then
    perform qcu.qcu_raise('QC409', 'SLOT_ALREADY_PASSED', 'Cannot reassign a request whose window has already passed.');
  end if;
  if r.capacity < b.expected_attendees or not (r.equipment @> b.required_equipment) or (r.broken_equipment && b.required_equipment) then
    perform qcu.qcu_raise('QC422', 'ROOM_UNSUITABLE');
  end if;
  v_close := qcu.qcu_closure_for(r.campus_id, b.time_slot);
  if v_close.id is not null then
    perform qcu.qcu_raise('QC409', 'CAMPUS_CLOSED', format('%s: %s', v_close.kind, v_close.reason));
  end if;

  -- Recompute routing for the destination room so reassigning cannot bypass AVR/admin or lab-owner rules.
  select * into u from qcu.users where id = b.requester_id;
  v_new_dept := coalesce(r.managing_department_id, u.department_id);
  v_req_level := case
    when r.requires_campus_admin_approval or b.is_special_event then 'CAMPUS_ADMIN'
    when u.role in ('DEAN','CAMPUS_ADMIN') or v_new_dept is null then 'CAMPUS_ADMIN'
    when u.role = 'DEPT_HEAD' and u.department_id = v_new_dept   then 'DEAN'
    else 'DEPT_HEAD' end;
  v_final_level := case
    when qcu.qcu_role_rank(v_req_level) > qcu.qcu_role_rank(b.approval_level) then v_req_level
    else b.approval_level end;

  v_check := b;
  v_check.room_id := p_new_room;
  v_check.approval_level := v_final_level;
  v_check.approving_department_id := v_new_dept;
  if not qcu.qcu_can_approve(p_actor_id, v_check) then
    perform qcu.qcu_raise('QC403', 'NOT_AUTHORIZED_TO_APPROVE',
      format('%s (%s) cannot reassign into %s (requires %s authority).', a.full_name, a.role, r.room_code, v_final_level));
  end if;

  perform qcu.qcu_set_actor(a.id, a.role, 'REASSIGN');
  perform qcu.release_stale_bookings(p_new_room);
  begin
    update qcu.room_bookings_and_requests
       set original_room_id = coalesce(original_room_id, room_id), room_id = p_new_room, status = 'APPROVED',
           approval_level = v_final_level, approving_department_id = v_new_dept,
           approver_id = p_actor_id, decided_at = v_now, decision_remarks = coalesce(p_remarks, 'Reassigned'),
           conflict_reason = null, conflicting_booking_id = null
     where id = b.id;
  exception when exclusion_violation then
    perform qcu.qcu_clear_actor();
    perform qcu.qcu_raise('QC409', 'NEW_ROOM_NOT_AVAILABLE', r.room_code || ' is taken at that time.');
  end;
  perform qcu.qcu_clear_actor();
  return 'APPROVED';
end $$;

-- ───────────────────────────── Edge 10: maintenance ─────────────────────────────
create function schedule_maintenance(p_room uuid, p_start timestamptz, p_end timestamptz, p_reason text, p_actor_id uuid)
returns uuid language plpgsql security definer set search_path = qcu, pg_temp as $$
declare
  a qcu.users; r qcu.rooms; v_slot tstzrange; v_id uuid; v_reason text;
  v_now timestamptz := qcu.qcu_now();
begin
  if p_start is null or p_end is null or p_end <= p_start then perform qcu.qcu_raise('QC422', 'INVALID_TIME_RANGE'); end if;
  if coalesce(trim(p_reason), '') = '' then perform qcu.qcu_raise('QC422', 'REASON_REQUIRED'); end if;
  if p_end <= v_now then perform qcu.qcu_raise('QC422', 'MAINTENANCE_IN_PAST', 'Maintenance window has already ended.'); end if;
  select * into a from qcu.users where id = p_actor_id and is_active and deleted_at is null;
  select * into r from qcu.rooms where id = p_room and deleted_at is null;
  if r.id is null then perform qcu.qcu_raise('QC404', 'ROOM_NOT_FOUND'); end if;
  if r.operational_status = 'DECOMMISSIONED' then
    perform qcu.qcu_raise('QC409', 'ROOM_DECOMMISSIONED', format('%s is decommissioned.', r.room_code));
  end if;
  if a.id is null or a.role not in ('FACILITIES','CAMPUS_ADMIN') or a.campus_id <> r.campus_id then
    perform qcu.qcu_raise('QC403', 'FACILITIES_ONLY', 'Only Campus Facilities / Campus Admin of this campus can block a room.');
  end if;
  v_slot := tstzrange(p_start, p_end, '[)');
  v_reason := format('Room maintenance: %s', trim(p_reason));
  perform qcu.qcu_lock_room(p_room);
  perform qcu.qcu_set_actor(a.id, a.role, 'FACILITIES');
  -- Maintenance overrides everything in the window: flag, don't silently delete.
  -- Kept inside the BEGIN block so an overlapping maintenance rejection rolls back any displacement.
  begin
    perform qcu.release_stale_bookings(p_room);
    update qcu.room_bookings_and_requests set status = 'NEEDS_REASSIGNMENT', conflict_reason = v_reason
     where room_id = p_room and time_slot && v_slot
       and ((source = 'ROOM_REQUEST' and status in ('APPROVED','CHECKED_IN'))
         or (source = 'OFFICIAL_CLASS' and status = 'SCHEDULED'));
    insert into qcu.room_bookings_and_requests (source, status, room_id, time_slot, requester_id, title)
    values ('MAINTENANCE', 'SCHEDULED', p_room, v_slot, a.id, trim(p_reason))
    returning id into v_id;                                     -- pending requests auto-rejected by trigger
  exception when exclusion_violation then
    perform qcu.qcu_clear_actor();
    perform qcu.qcu_raise('QC409', 'MAINTENANCE_ALREADY_SCHEDULED');
  end;
  perform qcu.qcu_clear_actor();
  return v_id;
end $$;

-- ───────────────────────────── Edges 8 + 9: housekeeping ─────────────────────────────
-- Correctness never depends on this running (reads use qcu_is_live_lock, approvals call
-- release_stale_bookings first), but it keeps queues and dashboards clean.
-- When p_room is null (background sweep), SKIP LOCKED avoids deadlocks with live approvals.
create function release_stale_bookings(p_room uuid default null)
returns table (expired int, no_shows int)
language plpgsql security definer set search_path = qcu, pg_temp as $$
declare
  v_now timestamptz := qcu.qcu_now(); v_e int; v_n int;
  v_ctx text := qcu.qcu_trusted_context();
begin
  perform qcu.qcu_set_internal_context('HOUSEKEEPING');
  if p_room is not null then
    update qcu.room_bookings_and_requests set status = 'EXPIRED', decided_at = v_now
     where status = 'PENDING' and lower(time_slot) <= v_now and room_id = p_room;
    get diagnostics v_e = row_count;
    update qcu.room_bookings_and_requests set status = 'NO_SHOW', released_at = v_now
     where status = 'APPROVED' and checked_in_at is null
       and (lower(time_slot) + qcu.qcu_setting_interval('no_show_grace') <= v_now or upper(time_slot) <= v_now)
       and room_id = p_room;
    get diagnostics v_n = row_count;
  else
    with doomed as (
      select id from qcu.room_bookings_and_requests
       where status = 'PENDING' and lower(time_slot) <= v_now
       order by id for update skip locked
    )
    update qcu.room_bookings_and_requests b set status = 'EXPIRED', decided_at = v_now
      from doomed where b.id = doomed.id;
    get diagnostics v_e = row_count;

    with doomed_ns as (
      select id from qcu.room_bookings_and_requests
       where status = 'APPROVED' and checked_in_at is null
         and (lower(time_slot) + qcu.qcu_setting_interval('no_show_grace') <= v_now or upper(time_slot) <= v_now)
       order by id for update skip locked
    )
    update qcu.room_bookings_and_requests b set status = 'NO_SHOW', released_at = v_now
      from doomed_ns where b.id = doomed_ns.id;
    get diagnostics v_n = row_count;
  end if;
  perform qcu.qcu_set_internal_context(v_ctx);
  return query select v_e, v_n;
end $$;

create function run_housekeeping()
returns table (action text, affected int)
language plpgsql security definer set search_path = qcu, pg_temp as $$
declare v_now timestamptz := qcu.qcu_now(); r record; v_c int; v_er int; v_esc int := 0;
begin
  perform qcu.qcu_set_actor(null, 'SYSTEM', 'HOUSEKEEPING');
  select * into r from qcu.release_stale_bookings(null);
  return query select 'expired_pending', r.expired;
  return query select 'no_show_released', r.no_shows;

  perform qcu.qcu_set_internal_context('HOUSEKEEPING');
  -- Expire orphaned NEEDS_REASSIGNMENT requests whose time window has passed.
  with doomed_nr as (
    select id from qcu.room_bookings_and_requests
     where source = 'ROOM_REQUEST' and status = 'NEEDS_REASSIGNMENT' and upper(time_slot) <= v_now
     order by id for update skip locked
  )
  update qcu.room_bookings_and_requests b set status = 'EXPIRED', decided_at = v_now
    from doomed_nr where b.id = doomed_nr.id;
  get diagnostics v_er = row_count;
  if v_er > 0 then
    return query select 'expired_reassignment', v_er;
  end if;

  -- Complete finished CHECKED_IN requests, MAINTENANCE windows, and OFFICIAL_CLASS sessions
  -- (keeps the partial GiST exclusion index small over a 100k-session semester).
  with finished as (
    select id from qcu.room_bookings_and_requests
     where upper(time_slot) <= v_now
       and ((source = 'ROOM_REQUEST' and status = 'CHECKED_IN')
         or (source in ('MAINTENANCE','OFFICIAL_CLASS') and status = 'SCHEDULED'))
     order by id for update skip locked
  )
  update qcu.room_bookings_and_requests b set status = 'COMPLETED'
    from finished where b.id = finished.id;
  get diagnostics v_c = row_count;
  return query select 'completed', v_c;

  -- Escalation: DEPT_HEAD → DEAN → CAMPUS_ADMIN after escalation_after (48 h) at the current level.
  -- Uses coalesce(escalated_at, created_at) so a Dept Head's own request starting at DEAN
  -- escalates to CAMPUS_ADMIN after 48 h (not 96 h), and each level gets the full window.
  for r in select * from qcu.room_bookings_and_requests
            where status = 'PENDING' and lower(time_slot) > v_now and approval_level in ('DEPT_HEAD','DEAN')
              and coalesce(escalated_at, created_at) + qcu.qcu_setting_interval('escalation_after') <= v_now
            order by id for update skip locked loop
    update qcu.room_bookings_and_requests
       set approval_level = case r.approval_level when 'DEPT_HEAD' then 'DEAN'::qcu.user_role else 'CAMPUS_ADMIN'::qcu.user_role end,
           escalated_at = v_now
     where id = r.id;
    insert into qcu.approval_audit_logs (booking_id, action, from_status, to_status, actor_role, remarks, approval_level)
    values (r.id, 'ESCALATED', 'PENDING', 'PENDING', 'SYSTEM',
            format('No decision within %s; escalated from %s', qcu.qcu_setting('escalation_after'), r.approval_level),
            case r.approval_level when 'DEPT_HEAD' then 'DEAN'::qcu.user_role else 'CAMPUS_ADMIN'::qcu.user_role end);
    v_esc := v_esc + 1;
  end loop;
  return query select 'escalated', v_esc;
  perform qcu.qcu_clear_actor();
end $$;

-- What a given head should see: live, future pending requests they are allowed to decide.
create function get_approval_queue(p_approver_id uuid)
returns table (request_id uuid, room_code text, building text, starts_at timestamptz, ends_at timestamptz,
               requester text, purpose request_purpose, title text, attendees int, approval_level user_role,
               competing_pending int, waiting_for interval)
language sql stable security definer set search_path = qcu, pg_temp as $$
  select b.id, r.room_code, bd.name, lower(b.time_slot), upper(b.time_slot), u.full_name, b.purpose, b.title,
         b.expected_attendees, b.approval_level,
         (select count(*)::int from qcu.room_bookings_and_requests c
           where c.status = 'PENDING' and c.room_id = b.room_id and c.time_slot && b.time_slot
             and c.id <> b.id and lower(c.time_slot) > qcu.qcu_now()),
         qcu.qcu_now() - b.created_at
    from qcu.room_bookings_and_requests b
    join qcu.rooms r on r.id = b.room_id and r.deleted_at is null and r.operational_status = 'ACTIVE' and r.is_requestable
    join qcu.buildings bd on bd.id = r.building_id and bd.deleted_at is null
    join qcu.users u on u.id = b.requester_id
   where b.status = 'PENDING' and lower(b.time_slot) > qcu.qcu_now()
     and qcu.qcu_can_approve(p_approver_id, b)
   order by lower(b.time_slot)
$$;
