-- Checks for the real New Academic Building data. Run after data/01_new_academic_building.sql
-- (and after 20_edge_cases.sql, which creates t.results and helpers).
set search_path = qcu, extensions, public;
\o /dev/null
select set_config('qcu.now', '2026-08-17 06:30+08', false);
create function t.nab(p_code text) returns uuid language sql as
  $$ select r.id from qcu.rooms r join qcu.buildings b on b.id = r.building_id where b.code = 'NAB' and r.room_code = p_code $$;

select t.ok('NAB data', 'all 41 rooms loaded across 7 floors',
  (select count(*) = 41 and count(distinct floor) = 7 from rooms r join buildings b on b.id = r.building_id where b.code = 'NAB'));
-- run_all.sh loads the data file twice; one row per room code proves it is safe to re-run.
select t.ok('NAB data', 're-running the data file creates no duplicates',
  (select count(*) = count(distinct lower(room_code)) from rooms r join buildings b on b.id = r.building_id where b.code = 'NAB'));
select t.ok('NAB data', '34 requestable rooms; offices, clinic, library, faculty room, cafe and IL101 hidden',
  (select count(*) filter (where is_requestable) = 34 from rooms r join buildings b on b.id = r.building_id where b.code = 'NAB'));
select t.ok('NAB data', 'default status search hides service rooms',
  not exists (select 1 from get_qcu_room_statuses('2026-08-18 08:00+08','2026-08-18 09:00+08')
               where room_code in ('IL101','IL103','IL104','IL201','IL202','IL502','NAB-2F-CAFE')));
select t.ok('NAB data', 'admins can still list them with include_non_requestable',
  (select count(*) = 7 from get_qcu_room_statuses('2026-08-18 08:00+08','2026-08-18 09:00+08', include_non_requestable => true)
    where building = 'New Academic Building' and not can_request));
select t.ok('NAB data', '3rd-floor lecture rooms: IL301A–IL306A',
  (select array_agg(room_code order by room_code) = array['IL301A','IL302A','IL303A','IL304A','IL305A','IL306A']
     from get_qcu_room_statuses('2026-08-18 08:00+08','2026-08-18 09:00+08',
            building_id => (select id from buildings where code = 'NAB'), room_type_filter => 'LECTURE', floor_filter => 3)));
select t.ok('NAB data', 'Com Labs found by desktop_pcs on the 5th floor',
  (select array_agg(room_code order by room_code) = array['IL503B','IL504B']
     from get_qcu_room_statuses('2026-08-18 08:00+08','2026-08-18 09:00+08', required_equipment => '{desktop_pcs}', floor_filter => 5)));
select t.ok('NAB data', 'display names, floor labels and capacity_verified come through',
  (select display_name = 'Speaker Feliciano Belmonte Center for Professional Continuing Education'
          and floor_label = 'Ground Floor' and not capacity_verified
     from get_qcu_room_statuses('2026-08-18 08:00+08','2026-08-18 09:00+08') where room_code = 'IL102'));
select t.err('NAB data', 'the Guidance Office cannot be requested',
  $$select qcu.submit_room_request(t.u('P-1001'), t.nab('IL103'), '2026-08-18 13:00+08', '2026-08-18 14:00+08','MEETING','x',5)$$,
  'ROOM_NOT_REQUESTABLE');
select t.err('NAB data', 'unknown room IL101 cannot be requested',
  $$select qcu.submit_room_request(t.u('P-1001'), t.nab('IL101'), '2026-08-18 13:00+08', '2026-08-18 14:00+08','MEETING','x',5)$$,
  'ROOM_NOT_REQUESTABLE');
select t.err('NAB data', 'a service room can''t be made requestable by mistake',
  $$update qcu.rooms set is_requestable = true where id = t.nab('IL104')$$, 'service_rooms_not_requestable');
select qcu.submit_room_request(t.u('P-1002'), t.nab('IL307A'), '2026-08-18 13:00+08', '2026-08-18 15:00+08',
       'SEMINAR', 'CS Week talk', 80) as nab_avr \gset
select t.ok('NAB data', 'IL307A Audio Visual Room routes to the Campus Admin',
  (select approval_level from room_bookings_and_requests where id = :'nab_avr') = 'CAMPUS_ADMIN');
select qcu.submit_room_request(t.u('P-1002'), t.nab('IL607'), '2026-08-18 13:00+08', '2026-08-18 15:00+08',
       'SEMINAR', 'Student Center forum', 80) as nab_avr6 \gset
select t.ok('NAB data', 'IL607 Student Center / AVR routes to the Campus Admin',
  (select approval_level from room_bookings_and_requests where id = :'nab_avr6') = 'CAMPUS_ADMIN');
select qcu.submit_room_request(t.u('P-1002'), t.nab('IL102'), '2026-08-18 13:00+08', '2026-08-18 15:00+08',
       'SEMINAR', 'CPE seminar', 60) as nab_cpe \gset
select t.ok('NAB data', 'IL102 CPE Center routes to the Campus Admin',
  (select approval_level from room_bookings_and_requests where id = :'nab_cpe') = 'CAMPUS_ADMIN');
select qcu.submit_room_request(t.u('P-1001'), t.nab('IL401'), '2026-08-18 13:00+08', '2026-08-18 15:00+08',
       'MAKEUP_CLASS', 'CC102 make-up', 40) as nab_lec \gset
select t.ok('NAB data', 'IL401 lecture room goes to the dept head and can be approved',
  (select final_status from approve_room_request(:'nab_lec', t.u('H-2001'))) = 'APPROVED');
select t.ok('NAB data', 'every NAB capacity is flagged unverified until Facilities confirms',
  (select bool_and(not capacity_verified) from rooms r join buildings b on b.id = r.building_id where b.code = 'NAB'));

-- Regression: displaced request CANNOT be reassigned into service rooms (Library IL202 cap 80 or Clinic IL104)!
select schedule_maintenance(t.nab('IL401'), '2026-08-18 12:00+08', '2026-08-18 16:00+08', 'Electrical check', t.u('F-5001')) as nab_maint \gset
select t.err('NAB data', 'displaced request cannot be reassigned into service room IL202 (Library, cap 80)',
  format($$select qcu.reassign_room_request(%L, t.nab('IL202'), t.u('A-4001'), 'Library bypass')$$, :'nab_lec'), 'ROOM_NOT_REQUESTABLE');
select t.err('NAB data', 'displaced request cannot be reassigned into service room IL104 (Clinic)',
  format($$select qcu.reassign_room_request(%L, t.nab('IL104'), t.u('A-4001'), 'Clinic bypass')$$, :'nab_lec'), 'ROOM_NOT_REQUESTABLE');
select t.err('NAB data', 'dept head cannot reassign displaced request into IL307A (AVR)',
  format($$select qcu.reassign_room_request(%L, t.nab('IL307A'), t.u('H-2001'), 'AVR bypass')$$, :'nab_lec'), 'NOT_AUTHORIZED_TO_APPROVE');
-- Regression: flipping is_requestable = false on an active room displaces future approved bookings and rejects pending ones
select qcu.submit_room_request(t.u('P-1001'), t.nab('IL505'), '2026-08-26 09:00+08', '2026-08-26 10:00+08', 'MEETING', 'Aux approved', 15) as nab_aux_app \gset
select count(*) from approve_room_request(:'nab_aux_app', t.u('H-2001')) \gset x_
select qcu.submit_room_request(t.u('P-1002'), t.nab('IL505'), '2026-08-26 11:00+08', '2026-08-26 12:00+08', 'MEETING', 'Aux pending', 15) as nab_aux_pend \gset
update rooms set is_requestable = false where id = t.nab('IL505');
select t.ok('NAB data', 'making a room non-requestable displaces approved booking and rejects pending request',
  t.status(:'nab_aux_app') = 'NEEDS_REASSIGNMENT' and t.status(:'nab_aux_pend') = 'REJECTED_CONFLICT');
-- Restore IL505 to keep DB clean
update rooms set is_requestable = true where id = t.nab('IL505');

\o
select area, name, case when ok then 'PASS' else 'FAIL' end as result, case when not ok then detail end as detail
  from t.results where area = 'NAB data' order by n;
select count(*) filter (where ok) as passed, count(*) filter (where not ok) as failed from t.results;
