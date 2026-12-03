-- =====================================================================================
-- QCU Room Availability & Request System — 03_availability.sql
-- Deliverable 2: get_qcu_room_statuses(...)
--
-- Status precedence for the queried window [query_start, query_end):
--   MAINTENANCE  room is under maintenance, or a maintenance window overlaps
--   CLOSED       holiday / class suspension covers the window (campus-wide)
--   TAKEN        an official class or a CHECKED-IN reservation overlaps AND is happening right now
--   RESERVED     an official class or an approved reservation overlaps, but it is not under way yet
--                (also: approved, inside the check-in grace period, not yet checked in)
--   AVAILABLE    nothing holds the room. pending_request_count shows interest but never blocks.
-- Approved bookings past the no-show grace without a check-in are treated as released immediately,
-- even before the housekeeping job marks them NO_SHOW.
-- =====================================================================================
set search_path = qcu, extensions, public;

create function get_qcu_room_statuses(
  query_start        timestamptz,
  query_end          timestamptz,
  campus_id          uuid    default null,
  building_id        uuid    default null,
  min_capacity       int     default 1,
  required_equipment text[]  default '{}',
  room_type_filter   room_type default null,
  floor_filter       int     default null,
  include_non_requestable boolean default false)
returns table (
  room_id               uuid,
  campus                campus_code,
  building              text,
  room_code             text,
  display_name          text,
  floor                 int,
  floor_label           text,
  room_type             room_type,
  capacity              int,
  equipment             text[],
  status                room_display_status,
  status_reason         text,
  occupant_source       booking_source,
  occupant_title        text,
  occupant_section      text,
  occupant_professor    text,
  occupant_from         timestamptz,
  occupant_until        timestamptz,
  next_title            text,
  next_professor        text,
  next_start            timestamptz,
  next_end              timestamptz,
  pending_request_count int,
  can_request           boolean,
  capacity_verified     boolean)
language plpgsql stable security definer set search_path = qcu, pg_temp as $$
#variable_conflict use_column
declare
  v_now   timestamptz := qcu.qcu_now();
  v_win   tstzrange;
  v_grace interval := qcu.qcu_setting_interval('no_show_grace');
begin
  if query_start is null or query_end is null or query_end <= query_start then
    perform qcu.qcu_raise('QC422', 'INVALID_TIME_RANGE', 'query_end must be after query_start.');
  end if;
  if query_end - query_start > qcu.qcu_setting_interval('max_status_window') then
    perform qcu.qcu_raise('QC422', 'WINDOW_TOO_LARGE');
  end if;
  v_win := tstzrange(query_start, query_end, '[)');

  return query
  with cand as (
    select r.id, r.campus_id, c.code as campus, bd.name as building, r.room_code, r.display_name, r.floor, r.floor_label,
           r.room_type, r.capacity, r.capacity_verified,
           r.equipment, r.operational_status, r.is_requestable
      from qcu.rooms r
      join qcu.buildings bd on bd.id = r.building_id and bd.deleted_at is null and bd.is_active
      join qcu.campuses  c  on c.id  = r.campus_id   and c.deleted_at is null  and c.is_active
     where r.deleted_at is null
       and r.operational_status <> 'DECOMMISSIONED'
       and (get_qcu_room_statuses.campus_id   is null or r.campus_id   = get_qcu_room_statuses.campus_id)
       and (get_qcu_room_statuses.building_id is null or r.building_id = get_qcu_room_statuses.building_id)
       and r.capacity >= coalesce(min_capacity, 1)
       and r.equipment @> coalesce(required_equipment, '{}')
       and not (r.broken_equipment && coalesce(required_equipment, '{}'))
       and (room_type_filter is null or r.room_type = room_type_filter)
       and (floor_filter is null or r.floor = floor_filter)
       and (include_non_requestable or r.is_requestable)          -- offices, clinic, library hidden by default
  ),
  -- Evaluate campus closures once per campus (<= 3 campuses) rather than once per room (500+ rooms).
  campus_closures as (
    select dc.campus_id, qcu.qcu_closure_for(dc.campus_id, v_win) as e
      from (select distinct cand.campus_id from cand) dc
  )
  select cand.id, cand.campus, cand.building, cand.room_code, cand.display_name, cand.floor, cand.floor_label,
         cand.room_type, cand.capacity, cand.equipment,
         st.status, st.reason,
         cur.source, cur.title, cur.section, cur.professor, lower(cur.time_slot), upper(cur.time_slot),
         nxt.title, nxt.professor, lower(nxt.time_slot), upper(nxt.time_slot),
         pend.n,
         (st.status = 'AVAILABLE' and cand.is_requestable and cand.operational_status = 'ACTIVE'),
         cand.capacity_verified
    from cand
    left join campus_closures cl on cl.campus_id = cand.campus_id
    -- what holds the room during the window (maintenance first, then whatever is under way, then earliest)
    left join lateral (
      select b.source, b.title, b.section, b.time_slot, b.status, u.full_name as professor,
             (b.time_slot @> v_now and (b.source = 'OFFICIAL_CLASS' or b.status = 'CHECKED_IN')) as in_progress
        from qcu.room_bookings_and_requests b
        join qcu.users u on u.id = b.requester_id
       where b.room_id = cand.id
         and b.time_slot && v_win
         and b.status in ('APPROVED','CHECKED_IN','SCHEDULED')                 -- uses the exclusion GIST index
         and (b.status <> 'APPROVED' or b.checked_in_at is not null
              or (upper(b.time_slot) > v_now and lower(b.time_slot) + v_grace > v_now))
       order by (b.source = 'MAINTENANCE') desc,
                (b.time_slot @> v_now and (b.source = 'OFFICIAL_CLASS' or b.status = 'CHECKED_IN')) desc,
                lower(b.time_slot)
       limit 1) cur on true
    -- next thing on this room's calendar after the window (uses active_room_start_idx B-tree seek)
    left join lateral (
      select b.title, b.time_slot, u.full_name as professor
        from qcu.room_bookings_and_requests b
        join qcu.users u on u.id = b.requester_id
       where b.room_id = cand.id
         and b.status in ('APPROVED','CHECKED_IN','SCHEDULED')
         and lower(b.time_slot) >= query_end
         and lower(b.time_slot) <  query_end + interval '14 days'
         and (b.status <> 'APPROVED' or b.checked_in_at is not null
              or (upper(b.time_slot) > v_now and lower(b.time_slot) + v_grace > v_now))
       order by lower(b.time_slot)
       limit 1) nxt on true
    -- interest that does not block: live pending requests
    left join lateral (
      select count(*)::int as n
        from qcu.room_bookings_and_requests p
       where p.room_id = cand.id and p.status = 'PENDING'
         and p.time_slot && v_win and lower(p.time_slot) > v_now) pend on true
    cross join lateral (
      select case
               when cand.operational_status = 'UNDER_MAINTENANCE' or cur.source = 'MAINTENANCE' then 'MAINTENANCE'
               when (cl.e).id is not null then 'CLOSED'
               when cur.in_progress        then 'TAKEN'
               when cur.source is not null then 'RESERVED'
               else 'AVAILABLE' end::qcu.room_display_status as status,
             case
               when cand.operational_status = 'UNDER_MAINTENANCE' then 'Room is under maintenance'
               when cur.source = 'MAINTENANCE' then 'Maintenance: ' || cur.title
               when (cl.e).id is not null then format('%s: %s', (cl.e).kind, (cl.e).reason)
               when cur.in_progress and cur.source = 'OFFICIAL_CLASS' then 'Class in session'
               when cur.in_progress then 'Approved request in use (checked in)'
               when cur.source = 'OFFICIAL_CLASS' then 'Official class scheduled'
               when cur.status = 'APPROVED' and lower(cur.time_slot) <= v_now then 'Approved; awaiting check-in'
               when cur.source is not null then 'Approved request'
               when pend.n > 0 then format('Free; %s pending request(s) under review', pend.n)
               else 'Free' end as reason) st
   order by cand.campus, cand.building, cand.floor, cand.room_code;
end $$;
