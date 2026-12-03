#!/usr/bin/env bash
# Two department heads approve competing requests for the same room and time at the same moment.
# Expect: exactly one APPROVED, the other REJECTED_CONFLICT, no deadlock, one lock in the room.
# Usage: tests/30_race.sh [database]   (run after run_all.sh)
set -euo pipefail
DB=${1:-qcu_rooms_test}
TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

CLOCK="select set_config('qcu.now', '2026-08-17 06:30+08', false);"
q() { psql -X -v ON_ERROR_STOP=1 -qAt -d "$DB" -c "set search_path=qcu,extensions,public; $CLOCK $1" | tail -1; }

CS=$(q "select submit_room_request(t.u('P-1001'), t.r('ACAD-302'), '2026-08-27 08:00+08', '2026-08-27 10:00+08', 'EXAM', 'CC102 midterm', 40)")
IT=$(q "select submit_room_request(t.u('P-1003'), t.r('ACAD-302'), '2026-08-27 09:00+08', '2026-08-27 11:00+08', 'EXAM', 'IT101 midterm', 40)")
echo "CS request $CS (→ CS head), IT request $IT (→ IT head)"

approve() {  # hold the transaction open after approving so the two really overlap
  psql -X -v ON_ERROR_STOP=1 -qAt -d "$DB" <<SQL
set search_path=qcu,extensions,public; $CLOCK
begin;
select '$2 head: ' || final_status || ' — ' || message from approve_room_request('$1', t.u('$3'), 'race test');
select pg_sleep(1.5);
commit;
SQL
}
approve "$CS" CS H-2001 > "$TMPDIR/race_cs.out" 2>&1 &
PID_CS=$!
approve "$IT" IT H-2002 > "$TMPDIR/race_it.out" 2>&1 &
PID_IT=$!

RC_CS=0; wait "$PID_CS" || RC_CS=$?
RC_IT=0; wait "$PID_IT" || RC_IT=$?

grep -h "head:" "$TMPDIR/race_cs.out" "$TMPDIR/race_it.out" || true
if [[ "$RC_CS" -ne 0 || "$RC_IT" -ne 0 ]] || grep -Eq "(ERROR|FATAL):" "$TMPDIR/race_cs.out" "$TMPDIR/race_it.out"; then
  cat "$TMPDIR/race_cs.out" "$TMPDIR/race_it.out" >&2
  echo "FAIL: an approver hit an error (deadlock?)" >&2
  exit 1
fi

RESULT=$(q "select string_agg(status::text, ',' order by status::text) from room_bookings_and_requests where id in ('$CS','$IT')")
LOCKS=$(q "select count(*) from room_bookings_and_requests where room_id = t.r('ACAD-302') and status in ('APPROVED','CHECKED_IN','SCHEDULED') and time_slot && qcu_slot('2026-08-27','08:00','11:00')")
echo "final statuses: $RESULT; room locks in window: $LOCKS"
[[ "$RESULT" == "APPROVED,REJECTED_CONFLICT" && "$LOCKS" == "1" ]] && echo "RACE TEST PASSED" || { echo "RACE TEST FAILED"; exit 1; }
