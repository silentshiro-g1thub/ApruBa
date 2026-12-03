-- =====================================================================================
-- QCU Room Availability & Request System — 02_logic.sql
-- Helpers, guard triggers, audit, conflict cascade, registrar sync, request workflow,
-- head approval, maintenance, housekeeping.
--
-- Error codes for the app (SQLSTATE):
--   QC403 not allowed   QC404 not found   QC409 conflict/state   QC422 invalid input   QC429 quota
--   23P01 exclusion_violation (only ever reaches the app if a write bypassed these functions)
-- =====================================================================================
set search_path = qcu, public;

-- ───────────────────────────── Helpers ─────────────────────────────

create function qcu_setting(p_key text) returns text language sql stable as
$$ select value from qcu.qcu_settings where key = p_key $$;

create function qcu_setting_interval(p_key text) returns interval language sql stable as
$$ select value::interval from qcu.qcu_settings where key = p_key $$;

-- now(), unless tests explicitly enabled time travel (never in production).
create function qcu_now() returns timestamptz language sql stable as $$
  select case when qcu.qcu_setting('allow_time_travel') = 'true'
               and nullif(current_setting('qcu.now', true), '') is not null
              then current_setting('qcu.now', true)::timestamptz
              else now() end
$$;

-- Local date + local times → half-open PHT range.
create function qcu_slot(d date, t1 time, t2 time) returns tstzrange
language sql immutable parallel safe as
$$ select tstzrange((d + t1) at time zone 'Asia/Manila', (d + t2) at time zone 'Asia/Manila', '[)') $$;

-- From a local time on a date to the next local midnight.
create function qcu_day_range(d date, from_time time default '00:00') returns tstzrange
language sql immutable parallel safe as
$$ select tstzrange((d + from_time) at time zone 'Asia/Manila', (d + 1)::timestamp at time zone 'Asia/Manila', '[)') $$;

create function qcu_role_rank(r user_role) returns int language sql immutable parallel safe as
$$ select case r when 'DEPT_HEAD' then 1 when 'DEAN' then 2 when 'CAMPUS_ADMIN' then 3 else 0 end $$;

-- Is this booking still holding its room at time p_at? (lazy no-show release, no cron needed)
create function qcu_is_live_lock(b_status request_status, b_slot tstzrange, b_checked_in timestamptz, p_at timestamptz)
returns boolean language sql stable as $$
  select b_status in ('CHECKED_IN','SCHEDULED')
      or (b_status = 'APPROVED' and (b_checked_in is not null
                                     or lower(b_slot) + qcu.qcu_setting_interval('no_show_grace') > p_at))
$$;

-- Campus-wide closure (holiday/suspension) overlapping a slot, if any.
create function qcu_closure_for(p_campus uuid, p_slot tstzrange)
returns qcu.schedule_exceptions language sql stable as $$
  select e.* from qcu.schedule_exceptions e
   where e.kind in ('HOLIDAY','SUSPENSION') and e.revoked_at is null
     and e.exception_date between (lower(p_slot) at time zone 'Asia/Manila')::date
                              and (upper(p_slot) at time zone 'Asia/Manila')::date
     and (e.campus_id is null or e.campus_id = p_campus)
     and qcu.qcu_day_range(e.exception_date, coalesce(e.closes_from, '00:00')) && p_slot
   order by e.created_at limit 1
$$;

-- Serialise all room-claiming writes per room (prevents deadlocks between approval + cascade).
create function qcu_lock_room(p_room uuid) returns void language sql as
$$ select pg_advisory_xact_lock(hashtextextended('qcu.room:' || p_room::text, 0)) $$;

create function qcu_set_actor(p_actor uuid, p_role user_role, p_context text default '') returns void
language sql as $$
  select set_config('qcu.actor_id', coalesce(p_actor::text, ''), true),
         set_config('qcu.actor_role', p_role::text, true),
         set_config('qcu.context', coalesce(p_context, ''), true);
$$;

create function qcu_raise(p_code text, p_message text, p_detail text default null, p_hint text default null)
returns void language plpgsql as $$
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
returns boolean language sql stable as $$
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
returns boolean language sql immutable as $$
  select (s, f, t) in (
    ('ROOM_REQUEST','PENDING','APPROVED'), ('ROOM_REQUEST','PENDING','REJECTED'),
    ('ROOM_REQUEST','PENDING','REJECTED_CONFLICT'), ('ROOM_REQUEST','PENDING','CANCELLED'),
    ('ROOM_REQUEST','PENDING','EXPIRED'),
    ('ROOM_REQUEST','APPROVED','CHECKED_IN'), ('ROOM_REQUEST','APPROVED','NO_SHOW'),
    ('ROOM_REQUEST','APPROVED','CANCELLED'), ('ROOM_REQUEST','APPROVED','COMPLETED'),
    ('ROOM_REQUEST','APPROVED','NEEDS_REASSIGNMENT'),
    ('ROOM_REQUEST','CHECKED_IN','COMPLETED'), ('ROOM_REQUEST','CHECKED_IN','NEEDS_REASSIGNMENT'),
    ('ROOM_REQUEST','NEEDS_REASSIGNMENT','APPROVED'), ('ROOM_REQUEST','NEEDS_REASSIGNMENT','CANCELLED'),
    ('OFFICIAL_CLASS','SCHEDULED','CANCELLED'), ('OFFICIAL_CLASS','SCHEDULED','NEEDS_REASSIGNMENT'),
    ('OFFICIAL_CLASS','SCHEDULED','COMPLETED'), ('OFFICIAL_CLASS','CANCELLED','SCHEDULED'),
    ('OFFICIAL_CLASS','NEEDS_REASSIGNMENT','SCHEDULED'), ('OFFICIAL_CLASS','NEEDS_REASSIGNMENT','CANCELLED'),
    ('OFFICIAL_CLASS','CANCELLED','NEEDS_REASSIGNMENT'),
    ('MAINTENANCE','SCHEDULED','CANCELLED'), ('MAINTENANCE','SCHEDULED','COMPLETED'))
$$;

-- INSERT guard: requests are born PENDING; classes only via registrar sync; maintenance only via facilities.
create function trg_booking_insert_guard() returns trigger language plpgsql as $$
declare v_ctx text := coalesce(current_setting('qcu.context', true), '');
begin
  if NEW.source = 'ROOM_REQUEST' and (NEW.status <> 'PENDING' or NEW.approver_id is not null) then
    perform qcu.qcu_raise('QC403', 'REQUESTS_START_PENDING', 'Professors cannot reserve directly; a head must approve.');
  elsif NEW.source = 'OFFICIAL_CLASS' and v_ctx <> 'REGISTRAR_SYNC' then
    perform qcu.qcu_raise('QC403', 'OFFICIAL_SCHEDULE_PROTECTED', 'Class sessions come only from the registrar master schedule.');
  elsif NEW.source = 'MAINTENANCE' and v_ctx <> 'FACILITIES' then
    perform qcu.qcu_raise('QC403', 'MAINTENANCE_VIA_FACILITIES_ONLY', 'Use schedule_maintenance().');
  end if;
  NEW.created_at := qcu.qcu_now(); NEW.updated_at := qcu.qcu_now();
  return NEW;
end $$;

-- UPDATE guard: immutable fields, state machine, official-schedule protection, approval authority.
create function trg_booking_update_guard() returns trigger language plpgsql as $$
declare v_ctx text := coalesce(current_setting('qcu.context', true), '');
begin
  if NEW.source <> OLD.source or NEW.requester_id <> OLD.requester_id or NEW.created_at <> OLD.created_at
     or NEW.schedule_id is distinct from OLD.schedule_id or NEW.session_date is distinct from OLD.session_date then
    perform qcu.qcu_raise('QC409', 'IMMUTABLE_FIELD', 'source, requester, schedule link and created_at never change');
  end if;
  if OLD.source = 'OFFICIAL_CLASS' and v_ctx not in ('REGISTRAR_SYNC','FACILITIES') then
    perform qcu.qcu_raise('QC403', 'OFFICIAL_SCHEDULE_PROTECTED', 'Official class sessions cannot be edited or overwritten.',
                          'Record a schedule_exceptions row; the registrar sync applies it.');
  end if;
  if NEW.status <> OLD.status and not qcu.qcu_valid_transition(OLD.source, OLD.status, NEW.status) then
    perform qcu.qcu_raise('QC409', format('INVALID_TRANSITION %s -> %s', OLD.status, NEW.status));
  end if;
  if OLD.source = 'ROOM_REQUEST' and (NEW.room_id is distinct from OLD.room_id or NEW.time_slot <> OLD.time_slot) then
    -- Only two edits are legal: an admin re-housing a displaced request, or shrinking the end (early release).
    if not (v_ctx = 'REASSIGN'
            or (NEW.room_id = OLD.room_id and lower(NEW.time_slot) = lower(OLD.time_slot) and NEW.time_slot <@ OLD.time_slot)) then
      perform qcu.qcu_raise('QC409', 'REQUEST_IS_IMMUTABLE', 'Room and time of a request cannot be edited.', 'Cancel it and submit a new request.');
    end if;
  end if;
  if qcu.qcu_role_rank(NEW.approval_level) < qcu.qcu_role_rank(OLD.approval_level) then
    perform qcu.qcu_raise('QC409', 'APPROVAL_LEVEL_CANNOT_DECREASE');
  end if;
  if OLD.source = 'ROOM_REQUEST' and NEW.status in ('APPROVED','REJECTED') and OLD.status in ('PENDING','NEEDS_REASSIGNMENT') then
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
create function trg_reject_competitors() returns trigger language plpgsql as $$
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

create function trg_booking_audit() returns trigger language plpgsql as $$
declare
  v_actor uuid := nullif(current_setting('qcu.actor_id', true), '')::uuid;
  v_role  text := nullif(current_setting('qcu.actor_role', true), '');
  v_sys   boolean;
  v_action text;
begin
  if TG_OP = 'INSERT' and NEW.source = 'OFFICIAL_CLASS' then return null; end if;   -- bulk registrar import
  if TG_OP = 'UPDATE' and NEW.status = OLD.status and NEW.room_id is not distinct from OLD.room_id
     and NEW.time_slot = OLD.time_slot then return null; end if;
  v_sys := NEW.status in ('REJECTED_CONFLICT','EXPIRED','NO_SHOW','NEEDS_REASSIGNMENT')
        or coalesce(current_setting('qcu.context', true), '') in ('REGISTRAR_SYNC','HOUSEKEEPING');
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

create function trg_audit_immutable() returns trigger language plpgsql as $$
begin
  perform qcu.qcu_raise('QC403', 'AUDIT_LOG_IS_IMMUTABLE', 'Audit rows can never be updated or deleted.');
  return null;
end $$;
create trigger audit_no_update before update or delete on approval_audit_logs
  for each row execute function trg_audit_immutable();
create trigger audit_no_truncate before truncate on approval_audit_logs
  for each statement execute function trg_audit_immutable();

-- ───────────────────────────── Soft deletes only ─────────────────────────────

create function trg_forbid_delete() returns trigger language plpgsql as $$
begin
  perform qcu.qcu_raise('QC403', 'HARD_DELETE_FORBIDDEN',
    format('%s rows are history; set deleted_at / is_active / revoked_at or change status instead.', TG_TABLE_NAME));
  return null;
end $$;
do $$
declare t text;
begin
  foreach t in array array['campuses','buildings','rooms','users','academic_terms','recurring_class_schedules',
                           'schedule_exceptions','room_bookings_and_requests','colleges','departments'] loop
    execute format('create trigger %I before delete on qcu.%I for each row execute function qcu.trg_forbid_delete()', t || '_no_delete', t);
    execute format('create trigger %I before truncate on qcu.%I for each statement execute function qcu.trg_forbid_delete()', t || '_no_truncate', t);
  end loop;
end $$;

create function trg_touch_updated_at() returns trigger language plpgsql as $$
begin NEW.updated_at := now(); return NEW; end $$;
create trigger rooms_touch before update on rooms for each row execute function trg_touch_updated_at();

-- A soft-deleted or decommissioned room: future locks are flagged, pending requests rejected.
create function trg_room_retired() returns trigger language plpgsql as $$
declare v_reason text := format('Room %s is no longer available', NEW.room_code);
begin
  if (NEW.deleted_at is not null and OLD.deleted_at is null)
     or (NEW.operational_status <> 'ACTIVE' and OLD.operational_status = 'ACTIVE') then
    perform set_config('qcu.context', 'FACILITIES', true);
    update qcu.room_bookings_and_requests set status = 'NEEDS_REASSIGNMENT', conflict_reason = v_reason
     where room_id = NEW.id and status in ('APPROVED','CHECKED_IN','SCHEDULED') and source <> 'MAINTENANCE'
       and upper(time_slot) > qcu.qcu_now();
    update qcu.room_bookings_and_requests set status = 'REJECTED_CONFLICT', conflict_reason = v_reason
     where room_id = NEW.id and status = 'PENDING';
    perform set_config('qcu.context', '', true);
  end if;
  return null;
end $$;
create trigger rooms_retired after update of deleted_at, operational_status on rooms
  for each row execute function trg_room_retired();

-- ───────────────────────────── Edge 3 + 6: registrar sync ─────────────────────────────
-- Turns the recurring master schedule + one-day exceptions into dated class sessions.
-- Idempotent. Never edits the master rows. Never rewrites sessions that already ended.
-- Classes outrank requests: an approved request in the way is flagged NEEDS_REASSIGNMENT.
create function sync_class_sessions(p_from date, p_to date, p_schedule uuid default null)
returns int language plpgsql security definer set search_path = qcu, public as $$
declare
  s        qcu.recurring_class_schedules;
  d        date;
  v_room   uuid; v_t1 time; v_t2 time;
  v_status qcu.request_status; v_reason text; v_slot tstzrange;
  v_ex     qcu.schedule_exceptions; v_close qcu.schedule_exceptions;
  v_cur    record;
  v_now    timestamptz := qcu.qcu_now();
  v_prev_ctx text := coalesce(current_setting('qcu.context', true), '');
  n        int := 0;
begin
  perform pg_advisory_xact_lock(hashtextextended('qcu.registrar_sync', 0));
  perform set_config('qcu.context', 'REGISTRAR_SYNC', true);

  for s in select * from qcu.recurring_class_schedules
            where (p_schedule is null or id = p_schedule) and starts_on <= p_to and ends_on >= p_from
            order by id loop
    for d in select g::date from generate_series(greatest(s.starts_on, p_from), least(s.ends_on, p_to), interval '1 day') g loop
      select b.id, b.status, b.room_id, b.time_slot into v_cur
        from qcu.room_bookings_and_requests b
       where b.source = 'OFFICIAL_CLASS' and b.schedule_id = s.id and b.session_date = d;
      if v_cur.id is not null and upper(v_cur.time_slot) <= v_now then continue; end if;   -- history is frozen

      if not s.is_active or s.deleted_at is not null or not (extract(dow from d)::int = any (s.days)) then
        -- schedule removed / day dropped from the pattern: cancel the future meeting if it exists
        if v_cur.id is not null and v_cur.status <> 'CANCELLED' then
          update qcu.room_bookings_and_requests set status = 'CANCELLED', conflict_reason = 'Removed from master schedule'
           where id = v_cur.id;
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

      if v_status = 'SCHEDULED' and v_room is not null then
        perform qcu.qcu_lock_room(v_room);
        update qcu.room_bookings_and_requests b
           set status = 'NEEDS_REASSIGNMENT',
               conflict_reason = format('Displaced by official class %s %s', s.subject_code, s.section)
         where b.source = 'ROOM_REQUEST' and b.room_id = v_room and b.time_slot && v_slot
           and b.status in ('APPROVED','CHECKED_IN');
      end if;

      begin
        if v_cur.id is null then
          insert into qcu.room_bookings_and_requests (source, status, room_id, time_slot, schedule_id, session_date,
                 requester_id, title, section, conflict_reason)
          values ('OFFICIAL_CLASS', v_status, v_room, v_slot, s.id, d, s.professor_id,
                  s.subject_code || ' – ' || s.subject_title, s.section, v_reason);
          n := n + 1;
        elsif v_cur.status is distinct from v_status or v_cur.room_id is distinct from v_room or v_cur.time_slot <> v_slot then
          update qcu.room_bookings_and_requests
             set status = v_status, room_id = v_room, time_slot = v_slot, conflict_reason = v_reason
           where id = v_cur.id;
          n := n + 1;
        end if;
      exception when exclusion_violation then
        -- Another official class or a maintenance window holds that room: registrar data problem.
        insert into qcu.schedule_import_issues (schedule_id, session_date, room_id, issue)
        values (s.id, d, v_room, format('%s %s overlaps another class or maintenance in this room', s.subject_code, s.section));
        if v_cur.id is null then
          insert into qcu.room_bookings_and_requests (source, status, room_id, time_slot, schedule_id, session_date,
                 requester_id, title, section, conflict_reason)
          values ('OFFICIAL_CLASS', 'NEEDS_REASSIGNMENT', v_room, v_slot, s.id, d, s.professor_id,
                  s.subject_code || ' – ' || s.subject_title, s.section, 'Room double-assigned in master schedule');
        elsif v_cur.status <> 'NEEDS_REASSIGNMENT' then
          update qcu.room_bookings_and_requests
             set status = 'NEEDS_REASSIGNMENT', conflict_reason = 'Room double-assigned in master schedule'
           where id = v_cur.id;
        end if;
      end;
    end loop;
  end loop;
  perform set_config('qcu.context', v_prev_ctx, true);
  return n;
end $$;

-- Master schedule changes re-sync their own sessions.
create function trg_schedule_changed() returns trigger language plpgsql as $$
begin
  perform qcu.sync_class_sessions(least(NEW.starts_on, coalesce(OLD.starts_on, NEW.starts_on)),
                                  greatest(NEW.ends_on, coalesce(OLD.ends_on, NEW.ends_on)), NEW.id);
  return null;
end $$;
create trigger schedule_changed after insert or update on recurring_class_schedules
  for each row execute function trg_schedule_changed();

-- Closures (holiday / suspension): flag approved requests, reject pending ones.
create function apply_campus_closure(e qcu.schedule_exceptions) returns void
language plpgsql as $$
declare v_slot tstzrange := qcu.qcu_day_range(e.exception_date, coalesce(e.closes_from, '00:00'));
        v_reason text := format('Campus closed (%s): %s', e.kind, e.reason);
begin
  update qcu.room_bookings_and_requests b set status = 'NEEDS_REASSIGNMENT', conflict_reason = v_reason
    from qcu.rooms r
   where r.id = b.room_id and (e.campus_id is null or r.campus_id = e.campus_id)
     and b.source = 'ROOM_REQUEST' and b.status in ('APPROVED','CHECKED_IN') and b.time_slot && v_slot;
  update qcu.room_bookings_and_requests b set status = 'REJECTED_CONFLICT', conflict_reason = v_reason, decided_at = qcu.qcu_now()
    from qcu.rooms r
   where r.id = b.room_id and (e.campus_id is null or r.campus_id = e.campus_id)
     and b.status = 'PENDING' and b.time_slot && v_slot;
end $$;

create function trg_exception_changed() returns trigger language plpgsql as $$
begin
  if NEW.kind in ('HOLIDAY','SUSPENSION') then
    if NEW.revoked_at is null then perform qcu.apply_campus_closure(NEW); end if;
    perform qcu.sync_class_sessions(NEW.exception_date, NEW.exception_date, null);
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
returns uuid language plpgsql security definer set search_path = qcu, public as $$
declare
  u qcu.users; r qcu.rooms; v_now timestamptz := qcu.qcu_now(); v_slot tstzrange;
  v_dept uuid; v_level qcu.user_role; v_id uuid; v_close qcu.schedule_exceptions; v_block record; v_open int;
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

  select * into r from qcu.rooms where id = p_room and deleted_at is null;
  if r.id is null then perform qcu.qcu_raise('QC404', 'ROOM_NOT_FOUND'); end if;
  if r.operational_status <> 'ACTIVE' or not r.is_requestable then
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
    perform qcu.qcu_raise('QC409', 'DUPLICATE_PENDING_REQUEST', 'You already have a pending request for this room and time.');
  end;
  perform set_config('qcu.remarks', '', true);
  return v_id;
end $$;

-- Deliverable 3: head approval with race handling and competitor cascade.
create function approve_room_request(p_request_id uuid, p_approver_id uuid, p_remarks text default null)
returns table (request_id uuid, final_status request_status, message text, auto_rejected_count int)
language plpgsql security definer set search_path = qcu, public as $$
declare
  v_room uuid; b qcu.room_bookings_and_requests; a qcu.users; v_now timestamptz := qcu.qcu_now();
  v_close qcu.schedule_exceptions; v_blk record; v_n int;
begin
  select room_id into v_room from qcu.room_bookings_and_requests where id = p_request_id and source = 'ROOM_REQUEST';
  if v_room is null then perform qcu.qcu_raise('QC404', 'REQUEST_NOT_FOUND'); end if;
  select * into a from qcu.users where id = p_approver_id;
  if a.id is null then perform qcu.qcu_raise('QC403', 'APPROVER_NOT_FOUND'); end if;

  -- 1. One approval per room at a time. A competing approver waits here, then sees the outcome.
  perform qcu.qcu_lock_room(v_room);
  perform qcu.qcu_set_actor(p_approver_id, a.role, 'APPROVAL');
  perform qcu.release_stale_bookings(v_room);                -- dead holds must not block a live approval

  select * into b from qcu.room_bookings_and_requests where id = p_request_id for update;
  if b.status <> 'PENDING' then
    return query select b.id, b.status,
      format('Request is no longer pending (%s)%s', b.status, coalesce(': ' || b.conflict_reason, '')), 0;
    return;
  end if;
  if lower(b.time_slot) <= v_now then                          -- edge 8: too late to approve
    update qcu.room_bookings_and_requests set status = 'EXPIRED', decided_at = v_now where id = b.id;
    return query select b.id, 'EXPIRED'::qcu.request_status, 'Start time already passed; request expired.', 0;
    return;
  end if;
  -- 2. Authority (also enforced by the update trigger, checked here for a friendly message).
  if not qcu.qcu_can_approve(p_approver_id, b) then
    perform qcu.qcu_raise('QC403', 'NOT_AUTHORIZED_TO_APPROVE',
      format('%s (%s) cannot approve a %s-level request routed to this department%s.', a.full_name, a.role, b.approval_level,
             case when a.id = b.requester_id then ' — it is their own request' else '' end));
  end if;
  v_close := qcu.qcu_closure_for((select campus_id from qcu.rooms where id = b.room_id), b.time_slot);
  if v_close.id is not null then
    update qcu.room_bookings_and_requests set status = 'REJECTED_CONFLICT', decided_at = v_now,
           conflict_reason = format('Campus closed (%s): %s', v_close.kind, v_close.reason) where id = b.id;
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
    return query select b.id, 'REJECTED_CONFLICT'::qcu.request_status,
      (select conflict_reason from qcu.room_bookings_and_requests where id = b.id), 0;
    return;
  end;
  select count(*) into v_n from qcu.room_bookings_and_requests
   where conflicting_booking_id = b.id and status = 'REJECTED_CONFLICT';
  return query select b.id, 'APPROVED'::qcu.request_status,
    format('Approved by %s. %s competing pending request(s) auto-rejected.', a.full_name, v_n), v_n;
end $$;

create function reject_room_request(p_request_id uuid, p_approver_id uuid, p_reason text)
returns request_status language plpgsql security definer set search_path = qcu, public as $$
declare b qcu.room_bookings_and_requests; a qcu.users;
begin
  if coalesce(trim(p_reason), '') = '' then perform qcu.qcu_raise('QC422', 'REJECTION_REASON_REQUIRED'); end if;
  select * into a from qcu.users where id = p_approver_id;
  select * into b from qcu.room_bookings_and_requests where id = p_request_id and source = 'ROOM_REQUEST' for update;
  if b.id is null then perform qcu.qcu_raise('QC404', 'REQUEST_NOT_FOUND'); end if;
  if b.status <> 'PENDING' then perform qcu.qcu_raise('QC409', 'REQUEST_NOT_PENDING', b.status::text); end if;
  perform qcu.qcu_set_actor(p_approver_id, coalesce(a.role, 'SYSTEM'), 'APPROVAL');
  update qcu.room_bookings_and_requests
     set status = 'REJECTED', approver_id = p_approver_id, decided_at = qcu.qcu_now(), decision_remarks = trim(p_reason)
   where id = b.id;                                             -- authority enforced by the update trigger
  return 'REJECTED';
end $$;

-- Requester withdraws (pending), cancels (approved, not started) or releases early (in progress).
create function cancel_room_request(p_request_id uuid, p_actor_id uuid, p_reason text default null)
returns request_status language plpgsql security definer set search_path = qcu, public as $$
declare b qcu.room_bookings_and_requests; a qcu.users; v_now timestamptz := qcu.qcu_now(); v_end timestamptz;
begin
  select * into a from qcu.users where id = p_actor_id and is_active;
  select * into b from qcu.room_bookings_and_requests where id = p_request_id and source = 'ROOM_REQUEST' for update;
  if b.id is null then perform qcu.qcu_raise('QC404', 'REQUEST_NOT_FOUND'); end if;
  if a.id is null or (a.id <> b.requester_id and not qcu.qcu_can_approve(a.id, b)) then
    perform qcu.qcu_raise('QC403', 'NOT_YOUR_REQUEST');
  end if;
  perform qcu.qcu_set_actor(a.id, a.role);
  perform set_config('qcu.remarks', coalesce(p_reason, ''), true);
  if b.status in ('PENDING','NEEDS_REASSIGNMENT') or (b.status = 'APPROVED' and lower(b.time_slot) > v_now) then
    update qcu.room_bookings_and_requests set status = 'CANCELLED' where id = b.id;
  elsif b.status in ('APPROVED','CHECKED_IN') and upper(b.time_slot) > v_now then
    -- Edge 9 (early release): keep the used part, free the rest, rounded up to 5 minutes.
    v_end := least(upper(b.time_slot),
                   greatest(lower(b.time_slot) + interval '5 minutes',
                            to_timestamp(ceil(extract(epoch from v_now) / 300) * 300)));
    update qcu.room_bookings_and_requests
       set status = 'COMPLETED', released_at = v_now, time_slot = tstzrange(lower(b.time_slot), v_end, '[)')
     where id = b.id;
  else
    perform qcu.qcu_raise('QC409', 'NOTHING_TO_CANCEL', b.status::text);
  end if;
  perform set_config('qcu.remarks', '', true);
  return (select status from qcu.room_bookings_and_requests where id = b.id);
end $$;

create function check_in_reservation(p_request_id uuid, p_actor_id uuid)
returns request_status language plpgsql security definer set search_path = qcu, public as $$
declare b qcu.room_bookings_and_requests; v_now timestamptz := qcu.qcu_now(); a qcu.users;
begin
  select * into b from qcu.room_bookings_and_requests where id = p_request_id and source = 'ROOM_REQUEST' for update;
  if b.id is null then perform qcu.qcu_raise('QC404', 'REQUEST_NOT_FOUND'); end if;
  if p_actor_id <> b.requester_id then perform qcu.qcu_raise('QC403', 'NOT_YOUR_REQUEST'); end if;
  if b.status = 'CHECKED_IN' then return b.status; end if;
  if b.status <> 'APPROVED' then perform qcu.qcu_raise('QC409', 'NOT_APPROVED', b.status::text); end if;
  if v_now < lower(b.time_slot) - qcu.qcu_setting_interval('checkin_opens_before') then
    perform qcu.qcu_raise('QC409', 'CHECKIN_TOO_EARLY');
  end if;
  select * into a from qcu.users where id = p_actor_id;
  perform qcu.qcu_set_actor(a.id, a.role);
  if not qcu.qcu_is_live_lock(b.status, b.time_slot, b.checked_in_at, v_now) then
    update qcu.room_bookings_and_requests set status = 'NO_SHOW' where id = b.id;   -- commit the release
    return 'NO_SHOW';
  end if;
  update qcu.room_bookings_and_requests set status = 'CHECKED_IN', checked_in_at = v_now where id = b.id;
  return 'CHECKED_IN';
end $$;

-- Re-house a displaced request (maintenance / closure / class priority). Needs approval authority.
create function reassign_room_request(p_request_id uuid, p_new_room uuid, p_actor_id uuid, p_remarks text default null)
returns request_status language plpgsql security definer set search_path = qcu, public as $$
declare b qcu.room_bookings_and_requests; a qcu.users; r qcu.rooms;
begin
  select * into a from qcu.users where id = p_actor_id;
  select * into r from qcu.rooms where id = p_new_room and deleted_at is null and operational_status = 'ACTIVE';
  if r.id is null then perform qcu.qcu_raise('QC404', 'ROOM_NOT_FOUND'); end if;
  perform qcu.qcu_lock_room(p_new_room);
  select * into b from qcu.room_bookings_and_requests where id = p_request_id and source = 'ROOM_REQUEST' for update;
  if b.status is distinct from 'NEEDS_REASSIGNMENT' then perform qcu.qcu_raise('QC409', 'NOT_AWAITING_REASSIGNMENT'); end if;
  if r.capacity < b.expected_attendees or not (r.equipment @> b.required_equipment) or (r.broken_equipment && b.required_equipment) then
    perform qcu.qcu_raise('QC422', 'ROOM_UNSUITABLE');
  end if;
  perform qcu.qcu_set_actor(a.id, a.role, 'REASSIGN');
  begin
    update qcu.room_bookings_and_requests
       set original_room_id = coalesce(original_room_id, room_id), room_id = p_new_room, status = 'APPROVED',
           approver_id = p_actor_id, decided_at = qcu.qcu_now(), decision_remarks = coalesce(p_remarks, 'Reassigned'),
           conflict_reason = null
     where id = b.id;
  exception when exclusion_violation then
    perform qcu.qcu_raise('QC409', 'NEW_ROOM_NOT_AVAILABLE', r.room_code || ' is taken at that time.');
  end;
  perform set_config('qcu.context', '', true);
  return 'APPROVED';
end $$;

-- ───────────────────────────── Edge 10: maintenance ─────────────────────────────
create function schedule_maintenance(p_room uuid, p_start timestamptz, p_end timestamptz, p_reason text, p_actor_id uuid)
returns uuid language plpgsql security definer set search_path = qcu, public as $$
declare a qcu.users; r qcu.rooms; v_slot tstzrange; v_id uuid; v_reason text;
begin
  if p_start is null or p_end is null or p_end <= p_start then perform qcu.qcu_raise('QC422', 'INVALID_TIME_RANGE'); end if;
  select * into a from qcu.users where id = p_actor_id and is_active and deleted_at is null;
  select * into r from qcu.rooms where id = p_room and deleted_at is null;
  if r.id is null then perform qcu.qcu_raise('QC404', 'ROOM_NOT_FOUND'); end if;
  if a.id is null or a.role not in ('FACILITIES','CAMPUS_ADMIN') or a.campus_id <> r.campus_id then
    perform qcu.qcu_raise('QC403', 'FACILITIES_ONLY', 'Only Campus Facilities / Campus Admin of this campus can block a room.');
  end if;
  v_slot := tstzrange(p_start, p_end, '[)');
  v_reason := format('Room maintenance: %s', p_reason);
  perform qcu.qcu_lock_room(p_room);
  perform qcu.qcu_set_actor(a.id, a.role, 'FACILITIES');
  -- Maintenance overrides everything in the window: flag, don't silently delete.
  update qcu.room_bookings_and_requests set status = 'NEEDS_REASSIGNMENT', conflict_reason = v_reason
   where room_id = p_room and time_slot && v_slot
     and ((source = 'ROOM_REQUEST' and status in ('APPROVED','CHECKED_IN'))
       or (source = 'OFFICIAL_CLASS' and status = 'SCHEDULED'));
  begin
    insert into qcu.room_bookings_and_requests (source, status, room_id, time_slot, requester_id, title)
    values ('MAINTENANCE', 'SCHEDULED', p_room, v_slot, a.id, p_reason)
    returning id into v_id;                                     -- pending requests auto-rejected by trigger
  exception when exclusion_violation then
    perform qcu.qcu_raise('QC409', 'MAINTENANCE_ALREADY_SCHEDULED');
  end;
  perform set_config('qcu.context', '', true);
  return v_id;
end $$;

-- ───────────────────────────── Edges 8 + 9: housekeeping ─────────────────────────────
-- Correctness never depends on this running (reads use qcu_is_live_lock, approvals call
-- release_stale_bookings first), but it keeps queues and dashboards clean.
create function release_stale_bookings(p_room uuid default null)
returns table (expired int, no_shows int) language plpgsql security definer set search_path = qcu, public as $$
declare v_now timestamptz := qcu.qcu_now(); v_e int; v_n int;
        v_ctx text := coalesce(current_setting('qcu.context', true), '');
begin
  perform set_config('qcu.context', 'HOUSEKEEPING', true);
  update qcu.room_bookings_and_requests set status = 'EXPIRED', decided_at = v_now
   where status = 'PENDING' and lower(time_slot) <= v_now and (p_room is null or room_id = p_room);
  get diagnostics v_e = row_count;
  update qcu.room_bookings_and_requests set status = 'NO_SHOW', released_at = v_now
   where status = 'APPROVED' and checked_in_at is null
     and lower(time_slot) + qcu.qcu_setting_interval('no_show_grace') <= v_now
     and (p_room is null or room_id = p_room);
  get diagnostics v_n = row_count;
  perform set_config('qcu.context', v_ctx, true);
  return query select v_e, v_n;
end $$;

create function run_housekeeping()
returns table (action text, affected int) language plpgsql security definer set search_path = qcu, public as $$
declare v_now timestamptz := qcu.qcu_now(); r record; v_c int; v_esc int := 0;
begin
  perform qcu.qcu_set_actor(null, 'SYSTEM', 'HOUSEKEEPING');
  select * into r from qcu.release_stale_bookings(null);
  return query select 'expired_pending', r.expired;
  return query select 'no_show_released', r.no_shows;
  perform set_config('qcu.context', 'HOUSEKEEPING', true);
  update qcu.room_bookings_and_requests set status = 'COMPLETED'
   where upper(time_slot) <= v_now and ((source = 'ROOM_REQUEST' and status = 'CHECKED_IN') or (source = 'MAINTENANCE' and status = 'SCHEDULED'));
  get diagnostics v_c = row_count;
  return query select 'completed', v_c;
  -- Escalation: DEPT_HEAD → DEAN → CAMPUS_ADMIN when nobody decides in time.
  for r in select * from qcu.room_bookings_and_requests
            where status = 'PENDING' and lower(time_slot) > v_now and approval_level in ('DEPT_HEAD','DEAN')
              and created_at + qcu.qcu_setting_interval('escalation_after')
                  * (case approval_level when 'DEPT_HEAD' then 1 else 2 end) <= v_now
            for update loop
    update qcu.room_bookings_and_requests
       set approval_level = case r.approval_level when 'DEPT_HEAD' then 'DEAN'::qcu.user_role else 'CAMPUS_ADMIN'::qcu.user_role end
     where id = r.id;
    insert into qcu.approval_audit_logs (booking_id, action, from_status, to_status, actor_role, remarks, approval_level)
    values (r.id, 'ESCALATED', 'PENDING', 'PENDING', 'SYSTEM',
            format('No decision within %s; escalated from %s', qcu.qcu_setting('escalation_after'), r.approval_level),
            case r.approval_level when 'DEPT_HEAD' then 'DEAN'::qcu.user_role else 'CAMPUS_ADMIN'::qcu.user_role end);
    v_esc := v_esc + 1;
  end loop;
  return query select 'escalated', v_esc;
  perform set_config('qcu.context', '', true);
end $$;

-- What a given head should see: live, future pending requests they are allowed to decide.
create function get_approval_queue(p_approver_id uuid)
returns table (request_id uuid, room_code text, building text, starts_at timestamptz, ends_at timestamptz,
               requester text, purpose request_purpose, title text, attendees int, approval_level user_role,
               competing_pending int, waiting_for interval)
language sql stable security definer set search_path = qcu, public as $$
  select b.id, r.room_code, bd.name, lower(b.time_slot), upper(b.time_slot), u.full_name, b.purpose, b.title,
         b.expected_attendees, b.approval_level,
         (select count(*)::int from qcu.room_bookings_and_requests c
           where c.status = 'PENDING' and c.room_id = b.room_id and c.time_slot && b.time_slot and c.id <> b.id),
         qcu.qcu_now() - b.created_at
    from qcu.room_bookings_and_requests b
    join qcu.rooms r on r.id = b.room_id
    join qcu.buildings bd on bd.id = r.building_id
    join qcu.users u on u.id = b.requester_id
   where b.status = 'PENDING' and lower(b.time_slot) > qcu.qcu_now()
     and qcu.qcu_can_approve(p_approver_id, b)
   order by lower(b.time_slot)
$$;
