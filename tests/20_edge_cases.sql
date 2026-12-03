-- QCU edge-case suite. Run after 01–04 and tests/10_seed_qcu.sql.
-- Every check writes PASS/FAIL into t.results; the script ends with a summary.
set search_path = qcu, public;
\set QUIET on
set client_min_messages = warning;

create table t.results (n serial, area text, name text, ok boolean, detail text);
create function t.ok(area text, name text, cond boolean, detail text default null) returns void language sql as
  $$ insert into t.results (area, name, ok, detail) values (area, name, coalesce(cond, false), detail) $$;
-- Runs SQL that must fail; passes if SQLSTATE or message matches. Rolled back either way.
create function t.err(area text, name text, sql text, want text) returns void language plpgsql as $$
declare st text; msg text;
begin
  execute sql;
  insert into t.results (area, name, ok, detail) values (area, name, false, 'expected error ' || want || ', none raised');
exception when others then
  get stacked diagnostics st = returned_sqlstate, msg = message_text;
  insert into t.results (area, name, ok, detail) values (area, name, st = want or msg like '%' || want || '%', st || ' ' || msg);
end $$;
create function t.at(ts text) returns void language sql as $$ select set_config('qcu.now', ts, false) $$;
create function t.status(id uuid) returns request_status language sql as $$ select status from qcu.room_bookings_and_requests where id = $1 $$;
create function t.room_status(code text, s text, e text) returns qcu.room_display_status language sql as
  $$ select status from qcu.get_qcu_room_statuses(s::timestamptz, e::timestamptz) where room_code = code $$;
create function t.session(subj text, d date) returns qcu.room_bookings_and_requests language sql as
  $$ select b.* from qcu.room_bookings_and_requests b join qcu.recurring_class_schedules s on s.id = b.schedule_id
      where s.subject_code = subj and b.session_date = d $$;

\o /dev/null
select t.at('2026-08-17 06:30+08');

-- ═════════ Edge 3 + 6: master schedule materialised, separate from requests ═════════
select t.ok('E3 registrar', 'CC102 has one session per Mon/Thu of the term',
  (select count(*) from room_bookings_and_requests b join recurring_class_schedules s on s.id = b.schedule_id
    where s.subject_code = 'CC102') = (select count(*) from generate_series('2026-08-10'::date, '2026-12-19', '1 day') g
                                         where extract(dow from g) in (1, 4)));
select t.ok('E3 registrar', 'room-TBA class (GEE1) is stored but blocks no room', (t.session('GEE1', '2026-08-19')).room_id is null);
select t.err('E3 registrar', 'app cannot edit an official class session',
  $$update qcu.room_bookings_and_requests set time_slot = qcu.qcu_slot('2026-08-17','07:00','08:00')
     where id = (t.session('CC102','2026-08-17')).id$$, 'OFFICIAL_SCHEDULE_PROTECTED');
select t.err('E3 registrar', 'app cannot insert an official class',
  $$insert into qcu.room_bookings_and_requests (source,status,room_id,time_slot,schedule_id,session_date,requester_id,title)
    values ('OFFICIAL_CLASS','SCHEDULED',t.r('ACAD-302'),qcu.qcu_slot('2026-08-18','07:00','08:00'),
            (select id from qcu.recurring_class_schedules limit 1),'2026-08-18',t.u('P-1001'),'fake')$$, 'OFFICIAL_SCHEDULE_PROTECTED');
select t.err('E3 registrar', 'professor cannot create an APPROVED row directly',
  $$insert into qcu.room_bookings_and_requests (source,status,room_id,time_slot,requester_id,purpose,title,expected_attendees,approval_level)
    values ('ROOM_REQUEST','APPROVED',t.r('ACAD-302'),qcu.qcu_slot('2026-08-18','08:00','09:00'),t.u('P-1001'),'EXAM','x',30,'DEPT_HEAD')$$,
  'REQUESTS_START_PENDING');

-- ═════════ Edge 4: back-to-back ═════════
select t.ok('E4 back-to-back', 'CC102 07–10 and CC101 10–13 both scheduled in TV-CL1',
  (t.session('CC102','2026-08-17')).status = 'SCHEDULED' and (t.session('CC101','2026-08-17')).status = 'SCHEDULED'
  and (t.session('CC102','2026-08-17')).room_id = (t.session('CC101','2026-08-17')).room_id);
select qcu.submit_room_request(t.u('P-1001'), t.r('TV-CL1'), '2026-08-17 13:00+08', '2026-08-17 15:00+08',
       'MAKEUP_CLASS', 'CC102 lab make-up', 35, '{desktop_pcs}') as req_b2b \gset
select final_status as b2b_status from qcu.approve_room_request(:'req_b2b', t.u('H-2001'), 'OK, right after CC101') \gset
select t.ok('E4 back-to-back', 'request 13:00–15:00 right after CC101 (ends 13:00) is approved', :'b2b_status' = 'APPROVED');

-- ═════════ Edge 5: zero-length, inverted, operating hours ═════════
select t.err('E5 time', 'inverted range rejected',
  $$select qcu.submit_room_request(t.u('P-1001'), t.r('ACAD-302'), '2026-08-18 10:00+08', '2026-08-18 09:00+08','EXAM','x',30)$$, 'INVALID_TIME_RANGE');
select t.err('E5 time', 'zero-length range rejected',
  $$select qcu.submit_room_request(t.u('P-1001'), t.r('ACAD-302'), '2026-08-18 10:00+08', '2026-08-18 10:00+08','EXAM','x',30)$$, 'INVALID_TIME_RANGE');
select t.err('E5 time', 'CHECK blocks an empty range even on raw insert',
  $$insert into qcu.room_bookings_and_requests (source,status,room_id,time_slot,requester_id,purpose,title,expected_attendees,approval_level)
    values ('ROOM_REQUEST','PENDING',t.r('ACAD-302'),tstzrange('2026-08-18 10:00+08','2026-08-18 10:00+08','[)'),t.u('P-1001'),'EXAM','x',30,'DEPT_HEAD')$$,
  'slot_half_open');
select t.err('E5 time', 'starts before 06:00 rejected',
  $$select qcu.submit_room_request(t.u('P-1001'), t.r('ACAD-302'), '2026-08-18 05:30+08', '2026-08-18 07:00+08','EXAM','x',30)$$, 'OUTSIDE_OPERATING_HOURS');
select t.err('E5 time', 'ends after 21:00 rejected',
  $$select qcu.submit_room_request(t.u('P-1001'), t.r('ACAD-302'), '2026-08-18 20:00+08', '2026-08-18 21:30+08','EXAM','x',30)$$, 'OUTSIDE_OPERATING_HOURS');
select t.err('E5 time', 'CHECK blocks out-of-hours on raw insert',
  $$insert into qcu.room_bookings_and_requests (source,status,room_id,time_slot,requester_id,purpose,title,expected_attendees,approval_level)
    values ('ROOM_REQUEST','PENDING',t.r('ACAD-302'),qcu.qcu_slot('2026-08-18','20:00','22:00'),t.u('P-1001'),'EXAM','x',30,'DEPT_HEAD')$$,
  'within_operating_hours');
select t.ok('E5 time', 'ending exactly at 21:00 is allowed',
  qcu.submit_room_request(t.u('P-1001'), t.r('ACAD-302'), '2026-08-18 19:00+08', '2026-08-18 21:00+08','EXAM','Night exam',30) is not null);
select t.err('E5 time', 'too soon (needs 30-min lead) rejected',
  $$select qcu.submit_room_request(t.u('P-1001'), t.r('ACAD-302'), '2026-08-17 06:45+08', '2026-08-17 07:30+08','EXAM','x',30)$$, 'TOO_SOON_OR_PAST');
select qcu.submit_room_request(t.u('P-1002'), t.r('ADM-AVR'), '2026-08-21 18:00+08', '2026-08-21 22:00+08',
       'ORG_EVENT', 'CS Society General Assembly', 200, '{sound_system}', true) as req_special \gset
select t.ok('E5 time', 'special event past 21:00 routes to CAMPUS_ADMIN',
  (select approval_level from room_bookings_and_requests where id = :'req_special') = 'CAMPUS_ADMIN');
select t.err('E5 time', 'dept head cannot approve a special event',
  format($$select * from qcu.approve_room_request(%L, t.u('H-2001'))$$, :'req_special'), 'NOT_AUTHORIZED_TO_APPROVE');
select t.ok('E5 time', 'campus admin approves the special event',
  (select final_status from qcu.approve_room_request(:'req_special', t.u('A-4001'), 'Approved with security detail')) = 'APPROVED');

-- ═════════ Request validation ═════════
select t.err('Input', 'room too small', $$select qcu.submit_room_request(t.u('P-1001'), t.r('TV-CL1'), '2026-08-18 13:00+08', '2026-08-18 14:00+08','EXAM','x',60)$$, 'ROOM_TOO_SMALL');
select t.err('Input', 'broken projector counts as missing', $$select qcu.submit_room_request(t.u('P-1001'), t.r('YB-205'), '2026-08-18 13:00+08', '2026-08-18 14:00+08','SEMINAR','x',30,'{projector}')$$, 'EQUIPMENT_UNAVAILABLE');
select t.err('Input', 'cannot request a slot that is already held', $$select qcu.submit_room_request(t.u('P-1003'), t.r('TV-CL1'), '2026-08-20 08:00+08', '2026-08-20 09:00+08','EXAM','x',30)$$, 'ROOM_NOT_AVAILABLE');
select t.err('Input', 'facilities staff cannot file room requests', $$select qcu.submit_room_request(t.u('F-5001'), t.r('ACAD-302'), '2026-08-18 13:00+08', '2026-08-18 14:00+08','MEETING','x',5)$$, 'ROLE_CANNOT_REQUEST');

-- ═════════ Edge 1: competing pending requests for the same lab ═════════
-- Santos (CS) and Reyes (IT) both want TV-CL1 (a CS-owned lab) Tue 18 Aug 13:00–16:00.
select qcu.submit_room_request(t.u('P-1002'), t.r('TV-CL1'), '2026-08-18 13:00+08', '2026-08-18 16:00+08',
       'MAKEUP_CLASS', 'CC101 make-up (SBCS-1B)', 35, '{desktop_pcs}') as req_santos \gset
select qcu.submit_room_request(t.u('P-1003'), t.r('TV-CL1'), '2026-08-18 13:00+08', '2026-08-18 16:00+08',
       'EXAM', 'IT101 hands-on quiz', 38, '{desktop_pcs}') as req_reyes \gset
select qcu.submit_room_request(t.u('P-1001'), t.r('TV-CL1'), '2026-08-18 15:00+08', '2026-08-18 17:00+08',
       'SEMINAR', 'Git workshop', 30) as req_partial \gset
select qcu.submit_room_request(t.u('P-1004'), t.r('TV-CL1'), '2026-08-18 16:00+08', '2026-08-18 18:00+08',
       'SEMINAR', 'Stats with spreadsheets', 30) as req_after \gset
select t.ok('E1 competition', 'several PENDING requests for one slot are allowed',
  t.status(:'req_santos') = 'PENDING' and t.status(:'req_reyes') = 'PENDING');
select t.ok('E1 competition', 'pending requests do not lock the room (still AVAILABLE, 3 pending)',
  (select status = 'AVAILABLE' and pending_request_count = 3
     from get_qcu_room_statuses('2026-08-18 13:00+08','2026-08-18 16:00+08') where room_code = 'TV-CL1'));
select t.ok('E1 competition', 'Reyes (IT) request routes to the CS head because CS owns the lab',
  (select approving_department_id = t.dept('CS') from room_bookings_and_requests where id = :'req_reyes'));
select t.ok('E1 competition', 'approval queue shows the CS head the competition',
  (select competing_pending = 2 from get_approval_queue(t.u('H-2001')) where request_id = :'req_santos'));
select t.err('E2 authority', 'IT head cannot approve a request routed to CS', format($$select * from qcu.approve_room_request(%L, t.u('H-2002'))$$, :'req_reyes'), 'NOT_AUTHORIZED_TO_APPROVE');
select t.err('E2 authority', 'a professor cannot approve anything', format($$select * from qcu.approve_room_request(%L, t.u('P-1001'))$$, :'req_reyes'), 'NOT_AUTHORIZED_TO_APPROVE');
select * from approve_room_request(:'req_santos', t.u('H-2001'), 'Make-up class takes priority') \gset ap_
select t.ok('E1 competition', 'CS head approves Santos; 2 overlapping requests auto-rejected',
  :'ap_final_status' = 'APPROVED' and :'ap_auto_rejected_count' = 2, :'ap_message');
select t.ok('E1 competition', 'Reyes → REJECTED_CONFLICT with the standard reason',
  (select status = 'REJECTED_CONFLICT' and conflict_reason = 'Slot claimed by another approved request'
          and conflicting_booking_id = :'req_santos'::uuid from room_bookings_and_requests where id = :'req_reyes'));
select t.ok('E1 competition', 'partial overlap (15:00–17:00) also rejected', t.status(:'req_partial') = 'REJECTED_CONFLICT');
select t.ok('E1 competition', 'back-to-back 16:00–18:00 request untouched', t.status(:'req_after') = 'PENDING');
select t.ok('E1 competition', 'approving the loser later just reports it is no longer pending',
  (select final_status = 'REJECTED_CONFLICT' and message like 'Request is no longer pending%' from approve_room_request(:'req_reyes', t.u('H-2001'))));
select t.ok('E1 competition', 'room now RESERVED, showing Santos as occupant',
  (select status = 'RESERVED' and occupant_professor = 'Prof. Maria Santos'
     from get_qcu_room_statuses('2026-08-18 13:00+08','2026-08-18 16:00+08') where room_code = 'TV-CL1'));
select t.ok('E11 audit', 'trail: SUBMITTED → AUTO_REJECTED_CONFLICT (system, triggered by the head)',
  (select array_agg(action order by id) = array['SUBMITTED','AUTO_REJECTED_CONFLICT']
          and bool_and(case when action = 'AUTO_REJECTED_CONFLICT' then actor_role = 'SYSTEM' and triggered_by_id = t.u('H-2001') else true end)
     from approval_audit_logs where booking_id = :'req_reyes'));
select t.ok('E11 audit', 'trail: approval records approver, role and remarks',
  exists (select 1 from approval_audit_logs where booking_id = :'req_santos' and action = 'APPROVED'
           and actor_id = t.u('H-2001') and actor_role = 'DEPT_HEAD' and remarks = 'Make-up class takes priority'));

-- The DB guard itself: a request slipped in raw and force-approved still cannot double-book.
insert into room_bookings_and_requests (source,status,room_id,time_slot,requester_id,purpose,title,expected_attendees,approval_level,approving_department_id)
values ('ROOM_REQUEST','PENDING',t.r('TV-CL1'),qcu_slot('2026-08-18','14:00','15:00'),t.u('P-1003'),'EXAM','raw',20,'DEPT_HEAD',t.dept('CS'))
returning id as req_raw \gset
select t.err('E1 competition', 'direct UPDATE to APPROVED over a held slot fails with 23P01',
  format($$update qcu.room_bookings_and_requests set status='APPROVED', approver_id=t.u('H-2001'), decided_at=now() where id=%L$$, :'req_raw'), '23P01');
select t.ok('E1 competition', 'approve function catches 23P01 and marks REJECTED_CONFLICT',
  (select final_status = 'REJECTED_CONFLICT' from approve_room_request(:'req_raw', t.u('H-2001'))));
select t.err('E1 competition', 'duplicate pending (same professor, room, time) rejected',
  $$select qcu.submit_room_request(t.u('P-1004'), t.r('TV-CL1'), '2026-08-18 16:30+08', '2026-08-18 17:30+08','SEMINAR','again',30)$$, 'DUPLICATE_PENDING_REQUEST');

-- Request vs official class: approval loses to the class.
insert into room_bookings_and_requests (source,status,room_id,time_slot,requester_id,purpose,title,expected_attendees,approval_level,approving_department_id)
values ('ROOM_REQUEST','PENDING',t.r('TV-CL1'),qcu_slot('2026-08-20','08:00','09:00'),t.u('P-1003'),'EXAM','raw over class',20,'DEPT_HEAD',t.dept('CS'))
returning id as req_over_class \gset
select t.ok('E3 registrar', 'approval over an official class → REJECTED_CONFLICT naming the class',
  (select final_status = 'REJECTED_CONFLICT' and message like 'Slot taken by official class CC102%' from approve_room_request(:'req_over_class', t.u('H-2001'))));

-- ═════════ Edge 2: no self-approval, escalation, college scope ═════════
select qcu.submit_room_request(t.u('H-2001'), t.r('ACAD-302'), '2026-08-18 14:00+08', '2026-08-18 15:00+08',
       'MEETING', 'CS faculty meeting', 20) as req_head \gset
select t.ok('E2 authority', 'a dept head''s own request escalates to DEAN', (select approval_level from room_bookings_and_requests where id = :'req_head') = 'DEAN');
select t.err('E2 authority', 'dept head cannot approve own request', format($$select * from qcu.approve_room_request(%L, t.u('H-2001'))$$, :'req_head'), 'NOT_AUTHORIZED_TO_APPROVE');
select t.err('E2 authority', 'CHECK forbids approver = requester even on raw UPDATE',
  format($$update qcu.room_bookings_and_requests set approver_id = requester_id where id = %L$$, :'req_head'), 'no_self_approval');
select t.ok('E2 authority', 'CCS dean approves it', (select final_status from approve_room_request(:'req_head', t.u('D-3001'))) = 'APPROVED');
select qcu.submit_room_request(t.u('P-1004'), t.r('ACAD-301'), '2026-08-19 09:00+08', '2026-08-19 10:00+08',
       'MAKEUP_CLASS', 'MATH1 consultation', 30) as req_math \gset
select t.err('E2 authority', 'CCS dean cannot approve a Mathematics (CAS) request', format($$select * from qcu.approve_room_request(%L, t.u('D-3001'))$$, :'req_math'), 'NOT_AUTHORIZED_TO_APPROVE');
select t.ok('E2 authority', 'Math head approves it', (select final_status from approve_room_request(:'req_math', t.u('H-2003'))) = 'APPROVED');
select t.err('E2 authority', 'rejection needs a reason', format($$select qcu.reject_room_request(%L, t.u('H-2001'), '  ')$$, :'req_after'), 'REJECTION_REASON_REQUIRED');

-- ═════════ Status display: TAKEN / RESERVED / next schedule ═════════
select t.at('2026-08-17 08:00+08');
select t.ok('Statuses', 'TV-CL1 at 08:00 Mon is TAKEN by CC102 (Dela Cruz); next is CC101 (Santos)',
  (select status = 'TAKEN' and occupant_title like 'CC102%' and occupant_professor = 'Prof. Juan Dela Cruz'
          and next_title like 'CC101%' and next_start = '2026-08-17 10:00+08'
     from get_qcu_room_statuses('2026-08-17 08:00+08','2026-08-17 09:00+08') where room_code = 'TV-CL1'));
select t.ok('Statuses', 'ACAD-301 Monday morning is AVAILABLE', t.room_status('ACAD-301','2026-08-17 08:00+08','2026-08-17 09:00+08') = 'AVAILABLE');
select t.ok('Statuses', 'TV-CL1 Thursday morning is RESERVED (future class)', t.room_status('TV-CL1','2026-08-20 07:00+08','2026-08-20 10:00+08') = 'RESERVED');
select t.ok('Filters', 'min capacity 100 → only the AVR',
  (select array_agg(room_code) = array['ADM-AVR'] from get_qcu_room_statuses('2026-08-18 08:00+08','2026-08-18 09:00+08', min_capacity => 100)));
select t.ok('Filters', 'projector filter excludes YB-205 (broken) and ACAD-302 (none)',
  (select not ('YB-205' = any (array_agg(room_code))) and not ('ACAD-302' = any (array_agg(room_code)))
     from get_qcu_room_statuses('2026-08-18 08:00+08','2026-08-18 09:00+08', required_equipment => '{projector}')));
select t.ok('Filters', 'campus + building + equipment filters combine',
  (select array_agg(room_code order by room_code) = array['TV-CL1','TV-CL2']
     from get_qcu_room_statuses('2026-08-18 08:00+08','2026-08-18 09:00+08', t.campus('SAN_BARTOLOME'),
                                t.bldg('SAN_BARTOLOME','TECHVOC'), 30, '{desktop_pcs}')));
select t.err('Filters', 'inverted query window rejected', $$select * from qcu.get_qcu_room_statuses('2026-08-18 09:00+08','2026-08-18 08:00+08')$$, 'INVALID_TIME_RANGE');
select t.at('2026-08-17 06:30+08');

-- ═════════ Edge 7: cancelled / rejected / expired never block ═════════
select cancel_room_request(:'req_santos', t.u('P-1002'), 'Class merged') as c_status \gset
select t.ok('E7 non-blocking', 'cancel the approved Santos booking', :'c_status' = 'CANCELLED');
select qcu.submit_room_request(t.u('P-1003'), t.r('TV-CL1'), '2026-08-18 13:00+08', '2026-08-18 16:00+08',
       'EXAM', 'IT101 hands-on quiz (resubmitted)', 38) as req_reyes2 \gset
select t.ok('E7 non-blocking', 'slot freed: Reyes resubmits and is approved despite old REJECTED_CONFLICT/CANCELLED rows',
  (select final_status from approve_room_request(:'req_reyes2', t.u('H-2001'))) = 'APPROVED');

-- ═════════ Edge 8: stale pending auto-expires ═════════
select qcu.submit_room_request(t.u('P-1001'), t.r('ACAD-302'), '2026-08-17 15:00+08', '2026-08-17 16:00+08',
       'MEETING', 'Thesis consultation', 10) as req_stale \gset
select t.at('2026-08-17 15:01+08');
select t.ok('E8 expiry', 'before the job runs, dead request is already hidden from counts and queues',
  (select pending_request_count = 0 from get_qcu_room_statuses('2026-08-17 15:00+08','2026-08-17 16:00+08') where room_code = 'ACAD-302')
  and not exists (select 1 from get_approval_queue(t.u('H-2001')) where request_id = :'req_stale'));
select t.ok('E8 expiry', 'approving after start time refuses and expires it',
  (select final_status = 'EXPIRED' from approve_room_request(:'req_stale', t.u('H-2001'))));
select t.ok('E8 expiry', 'housekeeping expires any remaining stale pending',
  (select affected >= 0 from run_housekeeping() where action = 'expired_pending') and t.status(:'req_stale') = 'EXPIRED');
select t.at('2026-08-17 06:30+08');

-- ═════════ Edge 9: no-show release, check-in, early release ═════════
select qcu.submit_room_request(t.u('P-1002'), t.r('ACAD-302'), '2026-08-18 08:00+08', '2026-08-18 10:00+08','EXAM','Prelim exam CC101',40) as req_noshow \gset
select qcu.submit_room_request(t.u('P-1001'), t.r('ACAD-301'), '2026-08-17 08:00+08', '2026-08-17 10:00+08','MAKEUP_CLASS','CC102 make-up lecture',40) as req_show \gset
select count(*) from approve_room_request(:'req_noshow', t.u('H-2001')) \gset x_
select count(*) from approve_room_request(:'req_show', t.u('H-2001')) \gset x_
select t.at('2026-08-17 07:00+08');
select t.err('E9 no-show', 'check-in more than 15 min early refused', format($$select qcu.check_in_reservation(%L, t.u('P-1001'))$$, :'req_show'), 'CHECKIN_TOO_EARLY');
select t.at('2026-08-17 07:55+08');
select t.ok('E9 no-show', 'check-in at 07:55 for 08:00', check_in_reservation(:'req_show', t.u('P-1001')) = 'CHECKED_IN');
select t.at('2026-08-17 08:30+08');
select t.ok('E9 no-show', 'checked-in reservation shows TAKEN', t.room_status('ACAD-301','2026-08-17 08:30+08','2026-08-17 09:00+08') = 'TAKEN');
select t.at('2026-08-17 09:02+08');
select cancel_room_request(:'req_show', t.u('P-1001'), 'Finished early') as rel_status \gset
select t.ok('E9 no-show', 'early release keeps 08:00–09:05, frees the rest',
  :'rel_status' = 'COMPLETED'
  and (select upper(time_slot) = '2026-08-17 09:05+08' from room_bookings_and_requests where id = :'req_show'));
select t.ok('E9 no-show', 'room AVAILABLE again after release', t.room_status('ACAD-301','2026-08-17 09:10+08','2026-08-17 10:00+08') = 'AVAILABLE');
select t.at('2026-08-18 08:10+08');
select t.ok('E9 no-show', 'within grace (08:10) the approved room is still RESERVED', t.room_status('ACAD-302','2026-08-18 08:10+08','2026-08-18 09:00+08') = 'RESERVED');
select t.at('2026-08-18 08:16+08');
select t.ok('E9 no-show', 'after grace (08:16) it is AVAILABLE even before the job runs', t.room_status('ACAD-302','2026-08-18 08:16+08','2026-08-18 09:00+08') = 'AVAILABLE');
select t.ok('E9 no-show', 'late check-in is refused and records NO_SHOW', check_in_reservation(:'req_noshow', t.u('P-1002')) = 'NO_SHOW');
select t.at('2026-08-17 06:30+08');

-- ═════════ Edge 10: maintenance ═════════
select qcu.submit_room_request(t.u('P-1004'), t.r('ACAD-301'), '2026-08-21 10:00+08', '2026-08-21 11:00+08','MEETING','MATH dept consultation',20) as req_m1 \gset
select count(*) from approve_room_request(:'req_m1', t.u('H-2003')) \gset x_
select qcu.submit_room_request(t.u('P-1001'), t.r('ACAD-301'), '2026-08-21 11:00+08', '2026-08-21 12:00+08','SEMINAR','Python seminar',30) as req_m2 \gset
select t.err('E10 maintenance', 'a professor cannot block a room', $$select qcu.schedule_maintenance(t.r('ACAD-301'), '2026-08-21 08:00+08', '2026-08-21 12:00+08', 'x', t.u('P-1001'))$$, 'FACILITIES_ONLY');
select schedule_maintenance(t.r('ACAD-301'), '2026-08-21 08:00+08', '2026-08-21 12:00+08', 'Aircon compressor replacement', t.u('F-5001')) as maint \gset
select t.ok('E10 maintenance', 'MATH1 class session in the window flagged NEEDS_REASSIGNMENT', (t.session('MATH1','2026-08-21')).status = 'NEEDS_REASSIGNMENT');
select t.ok('E10 maintenance', 'approved request flagged NEEDS_REASSIGNMENT with reason',
  (select status = 'NEEDS_REASSIGNMENT' and conflict_reason like 'Room maintenance:%' from room_bookings_and_requests where id = :'req_m1'));
select t.ok('E10 maintenance', 'pending request auto-rejected', t.status(:'req_m2') = 'REJECTED_CONFLICT');
select t.ok('E10 maintenance', 'room shows MAINTENANCE', t.room_status('ACAD-301','2026-08-21 09:00+08','2026-08-21 10:00+08') = 'MAINTENANCE');
select t.err('E10 maintenance', 'no new requests during maintenance', $$select qcu.submit_room_request(t.u('P-1001'), t.r('ACAD-301'), '2026-08-21 09:00+08', '2026-08-21 10:00+08','EXAM','x',30)$$, 'ROOM_NOT_AVAILABLE');
select reassign_room_request(:'req_m1', t.r('ACAD-302'), t.u('A-4001'), 'Moved due to aircon repair') as re_status \gset
select t.ok('E10 maintenance', 'campus admin re-houses the displaced request in ACAD-302',
  :'re_status' = 'APPROVED'
  and (select room_id = t.r('ACAD-302') and original_room_id = t.r('ACAD-301') from room_bookings_and_requests where id = :'req_m1'));

-- ═════════ Edge 6: Quezon City Day holiday, partial suspension, one-day room swap ═════════
select t.ok('E6 exceptions', 'IT101 is scheduled on Wed 19 Aug before the holiday is declared', (t.session('IT101','2026-08-19')).status = 'SCHEDULED');
insert into schedule_exceptions (kind, exception_date, campus_id, reason, created_by)
values ('HOLIDAY', '2026-08-19', null, 'Quezon City Day (special non-working holiday in QC)', t.u('R-6001'));
select t.ok('E6 exceptions', 'QC Day cancels that day''s IT101 meeting', (t.session('IT101','2026-08-19')).status = 'CANCELLED');
select t.ok('E6 exceptions', 'next Wednesday''s IT101 is untouched', (t.session('IT101','2026-08-26')).status = 'SCHEDULED');
select t.ok('E6 exceptions', 'master schedule row itself unchanged', (select days = '{3,6}' and is_active from recurring_class_schedules where subject_code = 'IT101'));
select t.ok('E6 exceptions', 'rooms show CLOSED on QC Day', t.room_status('TV-CL2','2026-08-19 13:00+08','2026-08-19 16:00+08') = 'CLOSED');
select t.ok('E6 exceptions', 'approved request that day flagged for reassignment', t.status(:'req_math') = 'NEEDS_REASSIGNMENT');
select t.err('E6 exceptions', 'new requests on QC Day refused', $$select qcu.submit_room_request(t.u('P-1001'), t.r('ACAD-302'), '2026-08-19 09:00+08', '2026-08-19 10:00+08','EXAM','x',30)$$, 'CAMPUS_CLOSED');
-- Typhoon: classes suspended from 12:00 noon on Thu 20 Aug.
insert into schedule_exceptions (kind, exception_date, campus_id, closes_from, reason, created_by)
values ('SUSPENSION', '2026-08-20', null, '12:00', 'PAGASA wind signal; QC LGU suspends classes from 12 nn', t.u('R-6001'))
returning id as susp \gset
select t.ok('E6 exceptions', 'noon suspension cancels CC101 (10–13) but keeps CC102 (07–10)',
  (t.session('CC101','2026-08-20')).status = 'CANCELLED' and (t.session('CC102','2026-08-20')).status = 'SCHEDULED');
update schedule_exceptions set revoked_at = now(), revoked_by = t.u('R-6001') where id = :'susp';
select t.ok('E6 exceptions', 'revoking the suspension restores CC101', (t.session('CC101','2026-08-20')).status = 'SCHEDULED');
-- One-day room swap: CC102 on Mon 24 Aug moves to ACAD-301.
insert into schedule_exceptions (kind, exception_date, schedule_id, new_room_id, reason, created_by)
values ('ROOM_REASSIGNMENT', '2026-08-24', (select id from recurring_class_schedules where subject_code = 'CC102'),
        t.r('ACAD-301'), 'TV-CL1 used for the IT certification exam', t.u('R-6001'));
select t.ok('E6 exceptions', 'room swap moves only that meeting',
  (t.session('CC102','2026-08-24')).room_id = t.r('ACAD-301') and (t.session('CC102','2026-08-27')).room_id = t.r('TV-CL1')
  and (select room_id = t.r('TV-CL1') from recurring_class_schedules where subject_code = 'CC102'));
select t.ok('E6 exceptions', 'TV-CL1 is free that Monday morning',
  t.room_status('TV-CL1','2026-08-24 07:00+08','2026-08-24 10:00+08') = 'AVAILABLE');

-- ═════════ Edge 3: late registrar import outranks requests ═════════
select qcu.submit_room_request(t.u('P-1001'), t.r('ACAD-302'), '2026-08-25 13:00+08', '2026-08-25 14:00+08','MEETING','Org adviser meeting',15) as req_pre \gset
select count(*) from approve_room_request(:'req_pre', t.u('H-2001')) \gset x_
select qcu.submit_room_request(t.u('P-1002'), t.r('ACAD-302'), '2026-08-28 13:00+08', '2026-08-28 14:00+08','MEETING','Pending meeting',15) as req_pre2 \gset
insert into recurring_class_schedules (term_id, mis_ref, subject_code, subject_title, section, professor_id, campus_id, room_id,
                                       days, start_time, end_time, starts_on, ends_on)
values ((select id from academic_terms), 'MIS-0099', 'IT102', 'Computer Programming 1', 'SBIT-1B', t.u('P-1003'),
        t.campus('SAN_BARTOLOME'), t.r('ACAD-302'), '{2,5}', '13:00', '16:00', '2026-08-24', '2026-12-19');
select t.ok('E3 registrar', 'late-imported class displaces the approved request (NEEDS_REASSIGNMENT)',
  (select status = 'NEEDS_REASSIGNMENT' and conflict_reason like 'Displaced by official class IT102%' from room_bookings_and_requests where id = :'req_pre'));
select t.ok('E3 registrar', 'and auto-rejects the pending one', t.status(:'req_pre2') = 'REJECTED_CONFLICT');
-- Registrar double-assigns a room: logged, not silently overwritten.
insert into recurring_class_schedules (term_id, mis_ref, subject_code, subject_title, section, professor_id, campus_id, room_id,
                                       days, start_time, end_time, starts_on, ends_on)
values ((select id from academic_terms), 'MIS-0100', 'CS101', 'Discrete Structures', 'SBCS-2A', t.u('P-1002'),
        t.campus('SAN_BARTOLOME'), t.r('TV-CL2'), '{3}', '14:00', '15:00', '2026-08-24', '2026-12-19');
select t.ok('E3 registrar', 'double-assigned room goes to schedule_import_issues, first class keeps the room',
  exists (select 1 from schedule_import_issues where issue like 'CS101%') and (t.session('IT101','2026-08-26')).status = 'SCHEDULED'
  and (t.session('CS101','2026-08-26')).status = 'NEEDS_REASSIGNMENT');

-- ═════════ Edge 11: immutability and soft deletes ═════════
select t.err('E11 audit', 'audit rows cannot be updated', $$update qcu.approval_audit_logs set remarks = 'edited'$$, 'AUDIT_LOG_IS_IMMUTABLE');
select t.err('E11 audit', 'audit rows cannot be deleted', $$delete from qcu.approval_audit_logs$$, 'AUDIT_LOG_IS_IMMUTABLE');
select t.err('E11 audit', 'audit log cannot be truncated', $$truncate qcu.approval_audit_logs cascade$$, 'AUDIT_LOG_IS_IMMUTABLE');
select t.err('E11 soft delete', 'rooms cannot be hard-deleted', $$delete from qcu.rooms where room_code = 'YB-205'$$, 'HARD_DELETE_FORBIDDEN');
select t.err('E11 soft delete', 'bookings cannot be hard-deleted', $$delete from qcu.room_bookings_and_requests$$, 'HARD_DELETE_FORBIDDEN');
select t.err('E11 soft delete', 'master schedules cannot be hard-deleted', $$delete from qcu.recurring_class_schedules$$, 'HARD_DELETE_FORBIDDEN');
update rooms set deleted_at = now() where room_code = 'YB-205';
select t.ok('E11 soft delete', 'soft-deleted room disappears from availability',
  not exists (select 1 from get_qcu_room_statuses('2026-08-18 08:00+08','2026-08-18 09:00+08') where room_code = 'YB-205'));
select t.ok('E11 audit', 'every request transition has a log row',
  (select count(*) = 0 from room_bookings_and_requests b
    where b.source = 'ROOM_REQUEST'
      and not exists (select 1 from approval_audit_logs l where l.booking_id = b.id and l.to_status = b.status)));
select t.err('E7 non-blocking', 'state machine: a REJECTED request can''t be revived',
  format($$update qcu.room_bookings_and_requests set status = 'PENDING' where id = %L$$, :'req_reyes'), 'INVALID_TRANSITION');

-- ═════════ Edge 2 (cont.): escalation. Runs last because it moves the clock forward and sweeps. ═════════
select qcu.submit_room_request(t.u('P-1003'), t.r('TV-CL2'), '2026-08-28 08:00+08', '2026-08-28 09:00+08',
       'EXAM', 'IT101 long quiz', 35) as req_slow \gset
select t.at('2026-08-19 07:00+08');
select count(*) from run_housekeeping() \gset hk_
select t.ok('E2 authority', 'undecided for 48 h → escalated to DEAN with an audit entry',
  (select approval_level from room_bookings_and_requests where id = :'req_slow') = 'DEAN'
  and exists (select 1 from approval_audit_logs where booking_id = :'req_slow' and action = 'ESCALATED'));
select t.ok('E2 authority', 'escalated request appears in the dean''s queue', exists (select 1 from get_approval_queue(t.u('D-3001')) where request_id = :'req_slow'));


\o
\set QUIET off
select area, name, case when ok then 'PASS' else 'FAIL' end as result, case when not ok then detail end as detail
  from t.results order by n;
select count(*) filter (where ok) as passed, count(*) filter (where not ok) as failed from t.results;
