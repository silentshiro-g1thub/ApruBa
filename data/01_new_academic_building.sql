-- =====================================================================================
-- QCU New Academic Building: real room list (from the team, 3 Dec 2026).
-- Safe to re-run: existing rooms are updated atomically via ON CONFLICT, not duplicated.
--
-- RE-RUN SEMANTICS:
--   • Existing rooms matched by (building_id, lower(room_code)) where deleted_at is null.
--   • Verified capacities (capacity_verified = true) and non-empty equipment lists filled in
--     by Facilities are preserved on re-run; placeholder capacities and empty equipment lists
--     receive updates from this script.
--   • Flipping a room to is_requestable = false (e.g. converting to a service room) fires
--     trg_room_retired, displacing future approved requests and rejecting pending ones.
--   • Renaming a room_code or removing a row from this script requires an explicit migration
--     (UPDATE rooms SET room_code = ... or SET deleted_at = now()); otherwise the old code
--     remains active to avoid accidental deletion of rooms added outside this script.
--
-- ASSUMPTIONS TO CONFIRM WITH FACILITIES (search for "VERIFY"):
--   • Campus: San Bartolome.
--   • Floors: Ground Floor = floor 1 (IL1xx), up to 7th Floor (IL7xx).
--   • Capacities are PLACEHOLDERS (capacity_verified = false) until real head counts arrive.
--   • Equipment lists are empty except where the room name implies it (Com Lab → desktop_pcs).
--     Equipment filters will skip these rooms until Facilities fills them in.
--   • IL101 had no description: kept out of requests until its use is known.
--   • Aux rooms (IL505, IL506) treated as bookable auxiliary classrooms.
--   • Lab ownership (which department head approves Com Lab / Robotics / ME / EE) is unset,
--     so requests go to the requester's own department head until managing_department_id is set.
-- =====================================================================================
set search_path = qcu, extensions, public;

insert into campuses (code, name) values ('SAN_BARTOLOME', 'QCU San Bartolome Campus')
on conflict (code) do nothing;

insert into buildings (campus_id, code, name, floor_count)
select id, 'NAB', 'New Academic Building', 7 from campuses where code = 'SAN_BARTOLOME'
on conflict (campus_id, lower(code)) where deleted_at is null do nothing;

with b as (select b.id, b.campus_id from buildings b join campuses c on c.id = b.campus_id
            where b.code = 'NAB' and c.code = 'SAN_BARTOLOME' and b.deleted_at is null),
src (room_code, display_name, floor, room_type, capacity, equipment, requestable, needs_admin) as (values
  -- Ground Floor
  ('IL101',  null,                                                                       1, 'AUXILIARY',      30, '{}'::text[],           false, false), -- VERIFY: use not given
  ('IL102',  'Speaker Feliciano Belmonte Center for Professional Continuing Education',  1, 'MULTIPURPOSE',  100, '{}',                   true,  true),  -- VERIFY capacity
  ('IL103',  'Guidance Office',                                                          1, 'OFFICE',          10, '{}',                   false, false),
  ('IL104',  'University Clinic',                                                        1, 'CLINIC',          10, '{}',                   false, false),
  -- 2nd Floor
  ('IL201',  'Librarian''s Office',                                                      2, 'OFFICE',           5, '{}',                   false, false),
  ('IL202',  'University Library',                                                       2, 'LIBRARY',         80, '{}',                   false, false),
  ('NAB-2F-CAFE', 'Cafe',                                                                2, 'CAFE',            40, '{}',                   false, false),
  -- 3rd Floor
  ('IL301A', null, 3, 'LECTURE', 45, '{}', true, false),
  ('IL302A', null, 3, 'LECTURE', 45, '{}', true, false),
  ('IL303A', null, 3, 'LECTURE', 45, '{}', true, false),
  ('IL304A', null, 3, 'LECTURE', 45, '{}', true, false),
  ('IL305A', null, 3, 'LECTURE', 45, '{}', true, false),
  ('IL306A', null, 3, 'LECTURE', 45, '{}', true, false),
  ('IL307A', 'Audio Visual Room', 3, 'AVR', 100, '{}', true, true),
  -- 4th Floor
  ('IL401', null, 4, 'LECTURE', 45, '{}', true, false),
  ('IL402', null, 4, 'LECTURE', 45, '{}', true, false),
  ('IL403', null, 4, 'LECTURE', 45, '{}', true, false),
  ('IL404', null, 4, 'LECTURE', 45, '{}', true, false),
  ('IL405', null, 4, 'LECTURE', 45, '{}', true, false),
  ('IL406', null, 4, 'LECTURE', 45, '{}', true, false),
  ('IL407', 'Robotics Lab', 4, 'ROBOTICS_LAB', 30, '{}', true, false),
  -- 5th Floor
  ('IL501',  'ME Room',   5, 'ENGINEERING_LAB', 30, '{}',             true,  false),   -- Mechanical Engineering (VERIFY)
  ('IL502',  'Faculty',   5, 'FACULTY_ROOM',    20, '{}',             false, false),
  ('IL503B', 'Com Lab',   5, 'COMPUTER_LAB',    40, '{desktop_pcs}',  true,  false),
  ('IL504B', 'Com Lab',   5, 'COMPUTER_LAB',    40, '{desktop_pcs}',  true,  false),
  ('IL505',  'Aux Room',  5, 'AUXILIARY',       30, '{}',             true,  false),
  ('IL506',  'Aux Room',  5, 'AUXILIARY',       30, '{}',             true,  false),
  ('IL507',  'EE Room',   5, 'ENGINEERING_LAB', 30, '{}',             true,  false),   -- Electrical Engineering (VERIFY)
  -- 6th Floor
  ('IL601', null, 6, 'LECTURE', 45, '{}', true, false),
  ('IL602', null, 6, 'LECTURE', 45, '{}', true, false),
  ('IL603', null, 6, 'LECTURE', 45, '{}', true, false),
  ('IL604', null, 6, 'LECTURE', 45, '{}', true, false),
  ('IL605', null, 6, 'LECTURE', 45, '{}', true, false),
  ('IL606', null, 6, 'LECTURE', 45, '{}', true, false),
  ('IL607', 'Student Center Room / Audio Visual Room', 6, 'AVR', 100, '{}', true, true),
  -- 7th Floor
  ('IL701A', 'Lecture Room', 7, 'LECTURE', 45, '{}', true, false),
  ('IL702A', 'Lecture Room', 7, 'LECTURE', 45, '{}', true, false),
  ('IL703A', 'Lecture Room', 7, 'LECTURE', 45, '{}', true, false),
  ('IL704A', 'Lecture Room', 7, 'LECTURE', 45, '{}', true, false),
  ('IL705A', 'Lecture Room', 7, 'LECTURE', 45, '{}', true, false),
  ('IL706A', 'Lecture Room', 7, 'LECTURE', 45, '{}', true, false)
)
insert into rooms (building_id, campus_id, room_code, display_name, floor, floor_label, room_type, capacity,
                   capacity_verified, equipment, is_requestable, requires_campus_admin_approval)
select b.id, b.campus_id, s.room_code, s.display_name, s.floor,
       qcu.qcu_floor_label(s.floor),
       s.room_type::room_type, s.capacity, false, s.equipment, s.requestable, s.needs_admin
  from src s cross join b
on conflict (building_id, lower(room_code)) where deleted_at is null do update
   set room_code                      = excluded.room_code,
       display_name                   = excluded.display_name,
       floor                          = excluded.floor,
       floor_label                    = excluded.floor_label,
       room_type                      = excluded.room_type,
       capacity                       = case when rooms.capacity_verified then rooms.capacity else excluded.capacity end,
       equipment                      = case when cardinality(rooms.equipment) > 0 then rooms.equipment else excluded.equipment end,
       is_requestable                 = excluded.is_requestable,
       requires_campus_admin_approval = excluded.requires_campus_admin_approval;
