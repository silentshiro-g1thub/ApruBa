-- =====================================================================================
-- QCU New Academic Building: real room list (from the team, 3 Dec 2026).
-- Safe to re-run: existing rooms are updated, not duplicated.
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
set search_path = qcu, public;

insert into campuses (code, name) values ('SAN_BARTOLOME', 'QCU San Bartolome Campus')
on conflict (code) do nothing;

insert into buildings (campus_id, code, name, floor_count)
select id, 'NAB', 'New Academic Building', 7 from campuses where code = 'SAN_BARTOLOME'
  and not exists (select 1 from buildings b where b.code = 'NAB' and b.campus_id = campuses.id and b.deleted_at is null);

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
),
upd as (
  update rooms r
     set display_name = s.display_name, floor = s.floor, room_type = s.room_type::room_type,
         is_requestable = s.requestable, requires_campus_admin_approval = s.needs_admin,
         floor_label = case s.floor when 1 then 'Ground Floor' when 2 then '2nd Floor' when 3 then '3rd Floor'
                                    else s.floor || 'th Floor' end
    from src s, b
   where r.building_id = b.id and lower(r.room_code) = lower(s.room_code) and r.deleted_at is null
  returning r.room_code
)
insert into rooms (building_id, campus_id, room_code, display_name, floor, floor_label, room_type, capacity,
                   capacity_verified, equipment, is_requestable, requires_campus_admin_approval)
select b.id, b.campus_id, s.room_code, s.display_name, s.floor,
       case s.floor when 1 then 'Ground Floor' when 2 then '2nd Floor' when 3 then '3rd Floor' else s.floor || 'th Floor' end,
       s.room_type::room_type, s.capacity, false, s.equipment, s.requestable, s.needs_admin
  from src s cross join b
 where not exists (select 1 from rooms r where r.building_id = b.id and lower(r.room_code) = lower(s.room_code) and r.deleted_at is null);
