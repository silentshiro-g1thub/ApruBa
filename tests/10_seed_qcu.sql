-- Sample QCU data for the test suite. People and room codes are fictional placeholders;
-- replace with the real registrar/facilities exports.
set search_path = qcu, extensions, public;
\set QUIET on
set client_min_messages = warning;

-- Test clock: "now" is Monday 17 Aug 2026, 06:30 PHT (week 2 of the 1st semester, AY 2026–2027).
update qcu_settings set value = 'true' where key = 'allow_time_travel';
select set_config('qcu.now', '2026-08-17 06:30+08', false);

insert into campuses (code, name) values
  ('SAN_BARTOLOME', 'QCU San Bartolome Campus'),
  ('BATASAN',       'QCU Batasan Campus'),
  ('SAN_FRANCISCO', 'QCU San Francisco Campus');

insert into buildings (campus_id, code, name, floor_count)
select c.id, b.code, b.name, b.floors
  from (values ('SAN_BARTOLOME','ACAD','Academic Building',5), ('SAN_BARTOLOME','TECHVOC','TechVoc Building',4),
               ('SAN_BARTOLOME','ADMIN','Admin Building',3),   ('SAN_BARTOLOME','YELLOW','Yellow Building',4),
               ('BATASAN','ACAD','Academic Building',4)) b(campus, code, name, floors)
  join campuses c on c.code = b.campus::campus_code;

insert into colleges (code, name) values ('CCS','College of Computer Studies'), ('CAS','College of Arts and Sciences');
insert into departments (college_id, code, name)
select co.id, d.code, d.name
  from (values ('CCS','CS','Computer Science'), ('CCS','IT','Information Technology'), ('CAS','MATH','Mathematics'))
       d(college, code, name) join colleges co on co.code = d.college;

create schema t;
create function t.campus(p_code text) returns uuid language sql as $$ select id from qcu.campuses where code = p_code::qcu.campus_code $$;
create function t.dept(p_code text)   returns uuid language sql as $$ select id from qcu.departments where code = p_code $$;
create function t.bldg(p_campus text, p_code text) returns uuid language sql as
  $$ select id from qcu.buildings where code = p_code and campus_id = t.campus(p_campus) $$;

insert into users (employee_no, full_name, email, role, department_id, college_id, campus_id) values
  ('P-1001','Prof. Juan Dela Cruz',   'jdelacruz@qcu.test', 'PROFESSOR',   t.dept('CS'),   null, t.campus('SAN_BARTOLOME')),
  ('P-1002','Prof. Maria Santos',     'msantos@qcu.test',   'PROFESSOR',   t.dept('CS'),   null, t.campus('SAN_BARTOLOME')),
  ('P-1003','Prof. Jose Reyes',       'jreyes@qcu.test',    'PROFESSOR',   t.dept('IT'),   null, t.campus('SAN_BARTOLOME')),
  ('P-1004','Prof. Ana Bautista',     'abautista@qcu.test', 'PROFESSOR',   t.dept('MATH'), null, t.campus('SAN_BARTOLOME')),
  ('H-2001','Dr. Ramon Garcia',       'rgarcia@qcu.test',   'DEPT_HEAD',   t.dept('CS'),   null, t.campus('SAN_BARTOLOME')),
  ('H-2002','Dr. Liza Mendoza',       'lmendoza@qcu.test',  'DEPT_HEAD',   t.dept('IT'),   null, t.campus('SAN_BARTOLOME')),
  ('H-2003','Dr. Carlo Ramos',        'cramos@qcu.test',    'DEPT_HEAD',   t.dept('MATH'), null, t.campus('SAN_BARTOLOME')),
  ('D-3001','Dr. Elena Villanueva',   'evillanueva@qcu.test','DEAN',       null, (select id from colleges where code='CCS'), t.campus('SAN_BARTOLOME')),
  ('A-4001','Engr. Mark Torres',      'mtorres@qcu.test',   'CAMPUS_ADMIN',null,           null, t.campus('SAN_BARTOLOME')),
  ('F-5001','Mr. Ben Aquino',         'baquino@qcu.test',   'FACILITIES',  null,           null, t.campus('SAN_BARTOLOME')),
  ('R-6001','Registrar Office',       'registrar@qcu.test', 'REGISTRAR',   null,           null, null);

create function t.u(p_emp text) returns uuid language sql as $$ select id from qcu.users where employee_no = p_emp $$;

insert into rooms (building_id, campus_id, room_code, floor, floor_label, room_type, capacity, equipment, broken_equipment,
                   managing_department_id, requires_campus_admin_approval, is_accessible) values
  (t.bldg('SAN_BARTOLOME','ACAD'),    t.campus('SAN_BARTOLOME'), 'ACAD-301', 3, qcu_floor_label(3), 'LECTURE',      45, '{projector,whiteboard,aircon}', '{}', null, false, false),
  (t.bldg('SAN_BARTOLOME','ACAD'),    t.campus('SAN_BARTOLOME'), 'ACAD-302', 3, qcu_floor_label(3), 'LECTURE',      45, '{whiteboard,electric_fans}',    '{}', null, false, false),
  (t.bldg('SAN_BARTOLOME','TECHVOC'), t.campus('SAN_BARTOLOME'), 'TV-CL1',   2, qcu_floor_label(2), 'COMPUTER_LAB', 40, '{desktop_pcs,aircon,smart_tv,whiteboard}', '{}', t.dept('CS'), false, true),
  (t.bldg('SAN_BARTOLOME','TECHVOC'), t.campus('SAN_BARTOLOME'), 'TV-CL2',   2, qcu_floor_label(2), 'COMPUTER_LAB', 40, '{desktop_pcs,aircon,projector}', '{}', t.dept('IT'), false, true),
  (t.bldg('SAN_BARTOLOME','ADMIN'),   t.campus('SAN_BARTOLOME'), 'ADM-AVR',  1, qcu_floor_label(1), 'AVR',         250, '{projector,sound_system,microphone,aircon}', '{}', null, true, true),
  (t.bldg('SAN_BARTOLOME','YELLOW'),  t.campus('SAN_BARTOLOME'), 'YB-205',   2, qcu_floor_label(2), 'LECTURE',      50, '{projector,whiteboard}', '{projector}', null, false, false),
  (t.bldg('BATASAN','ACAD'),          t.campus('BATASAN'),       'BAT-101',  1, qcu_floor_label(1), 'LECTURE',      40, '{whiteboard,aircon}', '{}', null, false, true);

create function t.r(p_code text) returns uuid language sql as $$ select id from qcu.rooms where room_code = p_code $$;

insert into academic_terms (code, name, starts_on, ends_on)
values ('2026-2027-1', '1st Semester AY 2026–2027', '2026-08-10', '2026-12-19');

-- Registrar master schedule (days: 1 Mon … 6 Sat). Inserting triggers session generation
-- via trg_schedule_changed -> sync_class_sessions() (no manual qcu.context needed).
insert into recurring_class_schedules (term_id, mis_ref, subject_code, subject_title, section, professor_id, campus_id,
                                       room_id, days, start_time, end_time, starts_on, ends_on)
select (select id from academic_terms), x.ref, x.subj, x.title, x.sec, t.u(x.prof), t.campus('SAN_BARTOLOME'),
       t.r(x.room), x.days::smallint[], x.st::time, x.et::time, '2026-08-10', '2026-12-19'
  from (values
    ('MIS-0001','CC102','Fundamentals of Programming',      'SBCS-1A','P-1001','TV-CL1',   '{1,4}','07:00','10:00'),
    ('MIS-0002','CC101','Introduction to Computing',        'SBCS-1B','P-1002','TV-CL1',   '{1,4}','10:00','13:00'),
    ('MIS-0003','MATH1','Mathematics in the Modern World',  'SBCS-1A','P-1004','ACAD-301', '{2,5}','07:00','10:00'),
    ('MIS-0004','IT101','Introduction to IT',               'SBIT-1A','P-1003','TV-CL2',   '{3,6}','13:00','16:00'),
    ('MIS-0005','GEE1', 'Gender and Society',               'SBCS-1C','P-1004', null,      '{3}',  '10:00','13:00')
  ) x(ref, subj, title, sec, prof, room, days, st, et);
