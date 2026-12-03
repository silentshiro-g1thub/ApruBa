# QCU Room Availability & Request System

Professors **cannot reserve rooms**. They submit a **Room Request**, and an authorised Department Head, Dean, or Campus Admin decides. Official classes come only from the Registrar/MIS master schedule and always outrank requests. Double-booking is prevented by the database itself.

## Run ApruBa?

Run `npm run dev` and open `http://127.0.0.1:3000`. The frontend has no package dependencies. Without Supabase settings it starts in demo mode. Use any fictional name and ID, and choose Student, Professor, Guard, or Head. Demo requests and room updates are saved in the current browser. Sign out from **Profile** to change roles, and reuse the same ID to return to a professor's requests.

### Connect Supabase

1. In the Supabase database, enable `btree_gist` in the `extensions` schema. On a fresh database, run `01_schema.sql`, `02_logic.sql`, and `03_availability.sql` in order. Apply `supabase/migration.sql` and then `supabase/frontend.sql`. Load `data/01_new_academic_building.sql` or your campus inventory.
2. Provision each user in `qcu.users` and in Supabase Auth with email/password. Set `auth_user_id` to the corresponding Auth user ID. The existing trigger also links a verified Auth account created after its matching QCU profile. The frontend gets its role from the linked profile. Use `STUDENT`, `PROFESSOR`, `FACILITIES` (Guard), or `DEPT_HEAD` (Head). Deans and Campus Admins also use the Requests Hub.
3. Start the frontend with the project URL and a Supabase **publishable** key. In PowerShell:

   ```powershell
   $env:SUPABASE_URL = 'https://your-project.supabase.co'
   $env:SUPABASE_PUBLISHABLE_KEY = 'sb_publishable_...'
   npm run dev
   ```

The live directory comes from the database inventory. Floor maps use schematic room layouts because the database has no architectural coordinates. Guard observations apply to current availability for one hour. They are campus-scoped, and official bookings, closures, and maintenance take priority. Scheduled requests and approvals use the existing Supabase RPCs and PostgreSQL booking rules. The `qcu` schema can stay outside the exposed PostgREST schemas.

```
01_schema.sql                      enums, tables, CHECKs, partial EXCLUDE USING GIST, B-tree/GIN/GiST indexes,
                                   internal trust token table (_internal_guard), qcu_floor_label()
02_logic.sql                       guard + audit + cascade triggers, registrar sync, request workflow,
                                   approve_room_request, reassign_room_request, maintenance, housekeeping, escalation
03_availability.sql                get_qcu_room_statuses(...) (now includes capacity_verified & batched closures)
04_security_and_jobs.sql           qcu_app / qcu_registrar roles, grants, default privileges, optional pg_cron job
supabase/migration.sql             Supabase production layer: auth.users linking, auth.uid()-bound public.* RPCs,
                                   RLS on every table, zero-impersonation grants
supabase/frontend.sql              Student role, campus directory, guard observations, and request history RPCs
data/01_new_academic_building.sql  REAL room list: New Academic Building (41 rooms, 7 floors). Safe to re-run.
tests/10_seed_qcu.sql              sample San Bartolome / Batasan data, AY 2026–2027 1st sem timetable
tests/20_edge_cases.sql            127 assertions covering all 11 edge cases + security/concurrency regressions
tests/30_race.sh                   two heads approve competing requests at the same moment
tests/40_new_academic_building.sql 20 checks on the real building data + service-room reassignment guards
run_all.sh                         builds a fresh DB and runs everything
AUDIT_REPORT.md                    full security, concurrency, correctness, performance & Supabase audit report
```

Run locally (Linux / macOS / WSL): `./run_all.sh qcu_rooms_test && tests/30_race.sh qcu_rooms_test`

## Key Security & Architecture Changes (Post-Audit)

See `AUDIT_REPORT.md` for the full findings table and benchmark details. Highlights of what was fixed:

- **Unforgeable internal trigger context (`qcu._internal_guard`)**: Callers can no longer spoof `SET LOCAL qcu.context = 'REGISTRAR_SYNC' | 'FACILITIES' | 'REASSIGN' | 'HOUSEKEEPING'` to bypass table triggers. Every `SECURITY DEFINER` function also uses `SET search_path = qcu, pg_temp` and resets session actor/context settings on exit.
- **Reassignment hardening (`reassign_room_request`)**: Now enforces `is_requestable = true` (blocking reassignment into service rooms like Clinic/Library/Office), re-evaluates destination room routing (blocking Dept Heads from reassigning into AVRs, other departments' labs, or other campuses), enforces campus closures, rejects past slots, and releases stale no-shows before claiming the room.
- **Authorization-before-mutation (`approve_room_request`, `reject_room_request`)**: Authority (`qcu_can_approve`) and active user status are verified *before* mutating state (`release_stale_bookings` / `EXPIRED`) or returning status details.
- **Concurrency & `READ COMMITTED` race fixes**: Strict global lock hierarchy (`registrar_sync` → `user` → `room` in ascending UUID order → row locks). `trg_room_retired`, `apply_campus_closure`, `submit_room_request`, `reject_room_request`, `cancel_room_request`, and `check_in_reservation` now acquire room advisory locks, eliminating lost updates under `READ COMMITTED` and quota races. Background sweeps in `run_housekeeping()` use `FOR UPDATE SKIP LOCKED`.
- **Registrar role & sync fixes**: Made `apply_campus_closure`, `trg_exception_changed`, and `trg_schedule_changed` `SECURITY DEFINER` so `qcu_registrar` can declare/revoke holidays and suspensions without permission errors. Moved approved-request displacement inside `sync_class_sessions`'s `BEGIN...EXCEPTION` block so a failed class import never falsely displaces an approved request. Added `import_issues_open_uq` (`NULLS NOT DISTINCT`) to prevent duplicate issue rows on re-sync, plus a composite `(room_id, campus_id)` FK on `recurring_class_schedules`.
- **Escalation & lifecycle fixes**: Added `escalated_at` so a Dept Head's own request (which starts at `DEAN`) escalates to `CAMPUS_ADMIN` after 48 h instead of 96 h. Cancelling an un-checked-in `APPROVED` booking past grace records `NO_SHOW` (not `COMPLETED`). Housekeeping now completes finished `OFFICIAL_CLASS` sessions and expires stale `NEEDS_REASSIGNMENT` requests.
- **Timezone & performance**: Changed `qcu_within_hours`, `qcu_slot`, and `qcu_day_range` from `IMMUTABLE` to `STABLE`; added partial B-tree indexes (`active_room_start_idx`, `active_end_idx`, `pending_escalation_idx`, `schedules_window_idx`); batched campus closure lookups once per campus in `get_qcu_room_statuses`; skipped non-matching dates and unchanged rows in `sync_class_sessions`.
- **Supabase production readiness (`supabase/migration.sql`)**: Links `qcu.users.auth_user_id → auth.users(id)` with verified-email auto-linking, enables RLS on all 14 `qcu.*` tables, revokes direct `qcu.*` write functions from `anon`/`authenticated`, and exposes `auth.uid()`-bound RPCs in `public.*` with no caller-supplied actor UUID.
- **NAB data (`data/01_new_academic_building.sql`)**: Uses atomic `ON CONFLICT ... DO UPDATE`, preserves verified capacities and populated equipment on re-run, uses `qcu_floor_label()`, and triggers `trg_room_retired` if a room flips to `is_requestable = false`.

## How it works

**One ledger.** `room_bookings_and_requests` holds every use of a room. `source` says where a row came from (`OFFICIAL_CLASS`, `ROOM_REQUEST`, `MAINTENANCE`), and `status` tracks its lifecycle. One partial constraint does the protecting:

```sql
exclude using gist (room_id with =, time_slot with &&) where (status in ('APPROVED','CHECKED_IN','SCHEDULED'))
```

`SCHEDULED` is the status of an active official class meeting or maintenance window. Together with `APPROVED` and `CHECKED_IN`, these are the room-locking states. `PENDING`, `REJECTED`, `REJECTED_CONFLICT`, `CANCELLED`, `EXPIRED`, `COMPLETED`, `NEEDS_REASSIGNMENT`, and `NO_SHOW` never block a room.

**The master schedule stays separate.** `recurring_class_schedules` holds the weekly patterns from MIS (Mon/Thu, Tue/Fri, Wed/Sat). `schedule_exceptions` holds one-day overrides. `sync_class_sessions()` combines them into dated class sessions in the ledger automatically, never edits master rows, and never rewrites sessions that have already ended.

**Writes only go through functions.** For backend-mediated deployments, the app connects as `qcu_app` (reads tables, writes only through `SECURITY DEFINER` functions). For direct Supabase browser clients, apply `supabase/migration.sql` so clients call `public.*` RPCs bound to `auth.uid()` under RLS.

## Approval routing

| Situation | Who decides |
|---|---|
| Ordinary request | Head of the room's **managing department** (e.g. CS owns its labs). If the room has none, the head of the requester's department. |
| Requester is that department's head | **Dean** of the college, so a head never approves their own request |
| AVR, gym, multipurpose, special events (outside 06:00–21:00 PHT), requests by deans or campus admins | **Campus Admin** of the room's campus |
| No decision within 48 h at current level | Escalates to the next level (`DEPT_HEAD` → `DEAN` → `CAMPUS_ADMIN`), logged in `approval_audit_logs` |

Higher roles can decide lower-level requests within their scope (Dean = college, Campus Admin = campus). Nobody can approve their own request.

## API

In backend-mediated mode (`qcu_app`), pass the authenticated user's `qcu.users.id`. In Supabase mode (`supabase/migration.sql`), call the `public.*` wrappers **without** any actor/requester/approver parameter (`auth.uid()` is used automatically).

| Function | Purpose |
|---|---|
| `get_qcu_room_statuses(query_start, query_end, campus_id, building_id, min_capacity, required_equipment [, room_type_filter, floor_filter, include_non_requestable])` | `AVAILABLE / TAKEN / RESERVED / MAINTENANCE / CLOSED`, current occupant, next booking, live pending count, `can_request`, and `capacity_verified` |
| `submit_room_request(...)` | Validates and routes a request. Returns its id. |
| `approve_room_request(request_id [, approver_id], remarks)` | Row: `final_status`, `message`, `auto_rejected_count` |
| `reject_room_request(request_id [, approver_id], reason)` | Reason required |
| `cancel_room_request(request_id [, actor_id], reason)` | Withdraws pending/displaced, cancels approved, records `NO_SHOW` if past grace, or ends checked-in booking early |
| `check_in_reservation(request_id [, actor_id])` | Opens 15 min before start. After the 15-min grace it records `NO_SHOW` instead. |
| `reassign_room_request(request_id, new_room_id [, actor_id], remarks)` | Moves a displaced request to a requestable, suitable, open room with destination authority check |
| `schedule_maintenance(room_id, start, end, reason [, actor_id])` | Facilities / Campus Admin of the room's campus only |
| `get_approval_queue([approver_id])` | Live future pending requests this person may decide, with live competition count |
| `run_housekeeping()` | Expires stale pending/reassignment rows, releases no-shows, completes finished bookings/classes/maintenance, escalates after 48 h. Run every minute. |

Error SQLSTATE codes: `QC403` not allowed · `QC404` not found · `QC409` conflict/state · `QC422` invalid input · `QC429` quota.

## Room types

Bookable: `LECTURE`, `COMPUTER_LAB`, `SCIENCE_LAB`, `ROBOTICS_LAB`, `ENGINEERING_LAB`, `AVR`, `MULTIPURPOSE`, `AUXILIARY`, `GYM`.
Service rooms (listed, never requestable, hidden by default): `OFFICE`, `LIBRARY`, `CLINIC`, `FACULTY_ROOM`, `CAFE`.
`AVR`, `GYM`, and `MULTIPURPOSE` always route to the Campus Admin (`big_venues_need_admin` CHECK + trigger guard).

## Things to confirm with QCU before production

See the **Open Questions** section in `AUDIT_REPORT.md` (NAB campus/capacities/equipment/IL101/Aux rooms/lab ownership, single Campus Admin self-request rule, cross-campus department head scope, combined sections, and policy timers).
