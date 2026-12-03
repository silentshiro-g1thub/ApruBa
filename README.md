<div align="center">

# ApruBa

**Is the room free? Who can approve it?**

Quezon City University · Room Availability & Request System

![PostgreSQL 16](https://img.shields.io/badge/PostgreSQL-16-19345A?style=for-the-badge&logo=postgresql&logoColor=white)
![CCS Hackathon](https://img.shields.io/badge/CCS-Hackathon-B32646?style=for-the-badge)
![MIT License](https://img.shields.io/badge/License-MIT-D6A849?style=for-the-badge)

[Demo](#demo) · [Approvals](#approvals) · [Database design](#database-design) · [API](#api) · [Edge cases](#edge-cases) · [Setup checklist](#setup-checklist)

</div>

---

Two professors need the same lab at 10 AM. Both see an opening. Both submit a request. What happens if two department heads click **Approve** at the same moment?

**Only one booking can stand.** ApruBa routes requests to the right decision-maker and lets PostgreSQL enforce the final result. Professors can request space, official classes take priority over requests, and maintenance can close a room to everyone.

| Campus coverage in the supplied building data | Approval policy | Test coverage in the draft |
| --- | --- | --- |
| 41 rooms across 7 floors of the New Academic Building | 48 hours before escalation · 15 minutes to check in | 99 assertions · 14 building checks · 1 concurrency scenario |

## Demo

Use PostgreSQL 16 and Bash from the repository root. Choose a **disposable test database** because the runner builds a fresh database.

```bash
./run_all.sh qcu_rooms_test && tests/30_race.sh qcu_rooms_test
```

**What to watch for**

1. Two pending requests can share a time slot. Neither holds the room.
2. The race script attempts both approvals concurrently. At most one overlapping booking can become active.
3. Compare that with adjacent bookings. A class ending at 10 AM leaves the room available for a booking starting exactly at 10 AM.

## Approvals

```mermaid
flowchart TD
  A[Professor submits request] --> B[Pending review]
  B --> C{Decision}
  C -->|Reject| D[Rejected]
  C -->|Approve| E{Slot still available?}
  E -->|No| F[Conflict]
  E -->|Yes| G[Approved]
  G -->|Checks in| H[Checked in]
  G -->|Misses grace period| I[No-show]
```

| **Situation** | **Who decides** |
| --- | --- |
| Ordinary request | Head of the room's **managing department** (e.g. CS owns its labs). If the room has none, the head of the requester's department. |
| Requester is that department's head | **Dean** of the college, so a head never approves their own request |
| AVR, gym, special events (outside 06:00–21:00), requests by deans or campus admins | **Campus Admin** of the room's campus |
| No decision within 48 h | Escalates to the next level, and the escalation is logged |

Higher roles can decide lower-level requests within their scope. A Dean's scope is their college, and a Campus Admin's is their campus.

## Database design

**One ledger.** `room_bookings_and_requests` holds every use of a room. `source` says where a row came from (`OFFICIAL_CLASS`, `ROOM_REQUEST`, `MAINTENANCE`), and `status` tracks its lifecycle. One partial constraint does the protecting:

```sql
exclude using gist (room_id with =, time_slot with &&) where (status in ('APPROVED','CHECKED_IN','SCHEDULED'))
```

`SCHEDULED` is the status of an active official class meeting or maintenance window. Together with `APPROVED` and `CHECKED_IN`, these are the four room-locking states in the campus policy (APPROVED, CHECKED_IN, OFFICIAL_CLASS, MAINTENANCE). `PENDING`, `REJECTED`, `REJECTED_CONFLICT`, `CANCELLED`, `EXPIRED` and `NO_SHOW` never block a room.

**The master schedule stays separate.** `recurring_class_schedules` holds the weekly patterns from MIS (Mon/Thu, Tue/Fri, Wed/Sat). `schedule_exceptions` holds one-day overrides. `sync_class_sessions()` combines them into dated class sessions in the ledger. It runs automatically whenever a schedule or exception is inserted or changed, never edits the master rows, and never rewrites sessions that have already ended.

**Writes only go through functions.** The app role (`qcu_app`) can read the tables but can only change data through the functions below. Triggers guard the table even against direct SQL:

- A request must be created as `PENDING`.
- Status changes must follow the state machine.
- Official class sessions can't be edited by the app.
- Only an authorised approver can approve or reject.
- `approver ≠ requester`, enforced by both a CHECK and a trigger.

## API

Pass the authenticated user's ID from the backend for actions that require an actor.

| **Function** | **Purpose** |
| --- | --- |
| `get_qcu_room_statuses(query_start, query_end, campus_id, building_id, min_capacity, required_equipment [, room_type_filter, floor_filter])` | `AVAILABLE / TAKEN / RESERVED / MAINTENANCE / CLOSED`, the current occupant (subject, section, professor), the next booking, the pending-request count and `can_request` |
| `submit_room_request(...)` | Validates and routes a request. Returns its id. |
| `approve_room_request(request_id, approver_id, remarks)` | Row: `final_status`, `message`, `auto_rejected_count` |
| `reject_room_request(request_id, approver_id, reason)` | Reason required |
| `cancel_room_request(request_id, actor_id, reason)` | Withdraws a pending request, cancels a future booking, or ends an in-progress booking early |
| `check_in_reservation(request_id, actor_id)` | Opens 15 min before start. After the 15-min grace it records `NO_SHOW` instead. |
| `reassign_room_request(request_id, new_room_id, actor_id, remarks)` | Moves a displaced request to a new room |
| `schedule_maintenance(room_id, start, end, reason, actor_id)` | Facilities / Campus Admin only |
| `get_approval_queue(approver_id)` | Live pending requests this person may decide, with a competition count |
| `run_housekeeping()` | Expires stale requests, releases no-shows, completes finished bookings, escalates. Run every minute. |

Errors use SQLSTATE codes the app can map: `QC403` not allowed · `QC404` not found · `QC409` conflict/state · `QC422` invalid input · `QC429` quota. The message is a stable code such as `ROOM_NOT_AVAILABLE` or `NOT_AUTHORIZED_TO_APPROVE`.

## Edge cases

1. **Competing pending requests.** Many `PENDING` rows are allowed for one slot. When one is approved, the cascade trigger marks every overlapping pending request `REJECTED_CONFLICT` with "Slot claimed by another approved request". Approvals on the same room are serialised with an advisory lock, so two heads can't deadlock, and the exclusion constraint is the final guard (`23P01` is caught). Tested with two live sessions.
2. **Role authority and escalation.** `qcu_can_approve` is checked in the function and again in the update trigger. A CHECK enforces `no_self_approval`. Escalation runs inside `run_housekeeping`.
3. **Registrar priority.** Class sessions can only be written by the sync, so the app can't overwrite them. An approval that collides with a class is rejected and names the class. If a class is imported late, it displaces approved requests (`NEEDS_REASSIGNMENT`) and rejects pending ones. A room assigned to two classes by mistake is logged in `schedule_import_issues`.
4. **Back-to-back.** Ranges are half-open `[)`, so 07–10 and 10–13 can coexist.
5. **Zero-length, inverted and out-of-hours.** A `slot_half_open` CHECK and a `within_operating_hours` CHECK (06:00–21:00 PHT, same day) apply unless `is_special_event`, which forces Campus Admin approval.
6. **Recurring schedules with one-day exceptions.** `HOLIDAY` and `SUSPENSION` can cover all campuses or one, for the whole day or from a set time (e.g. "from 12 nn"). `CLASS_CANCELLED`, `ROOM_REASSIGNMENT` and `TIME_CHANGE` apply to a single meeting. Revoking an exception restores the meetings.
7. **Dead records don't block.** Only the room-locking statuses are in the EXCLUDE predicate.
8. **Stale pending requests.** They're hidden from counts and queues once their start time passes, the approve function refuses and expires them, and housekeeping sweeps the rest.
9. **No-shows and early release.** An approved booking with no check-in by start + 15 min stops blocking immediately (lazy release in every read), even before the sweep marks it `NO_SHOW`. Releasing early keeps the time already used, rounded up to 5 min.
10. **Maintenance.** It overrides everything in its window. Approved requests and class sessions there are flagged `NEEDS_REASSIGNMENT`, and pending requests are rejected. Soft-deleting or decommissioning a room does the same.
11. **Audit and soft deletes.** Every transition is written to `approval_audit_logs` with actor, role, the person whose action triggered a system change, remarks, room and time changes, and approval level. UPDATE, DELETE and TRUNCATE on the log raise errors. Hard DELETE is blocked on every core table.

## Room types

Rooms people can request: `LECTURE`, `COMPUTER_LAB`, `SCIENCE_LAB`, `ROBOTICS_LAB`, `ENGINEERING_LAB`, `AVR`, `MULTIPURPOSE`, `AUXILIARY`, `GYM`. Service rooms, listed but never requestable (enforced by a CHECK): `OFFICE`, `LIBRARY`, `CLINIC`, `FACULTY_ROOM`, `CAFE`. `AVR`, `GYM` and `MULTIPURPOSE` always route to the Campus Admin. `get_qcu_room_statuses` hides service rooms unless `include_non_requestable => true`. Rooms also have `display_name`, `floor_label` (QCU convention: Ground Floor = floor 1) and `capacity_verified`.

## Repository guide

```
01_schema.sql            enums, tables, CHECKs, partial EXCLUDE USING GIST, B-tree/GIN/GiST indexes
02_logic.sql             guard + audit + cascade triggers, registrar sync, request workflow,
                         approve_room_request, maintenance, housekeeping, escalation
03_availability.sql      get_qcu_room_statuses(...)
04_security_and_jobs.sql qcu_app / qcu_registrar roles, grants, optional pg_cron job
data/01_new_academic_building.sql  REAL room list: New Academic Building (41 rooms, 7 floors). Safe to re-run.
tests/10_seed_qcu.sql    sample San Bartolome / Batasan data, AY 2026–2027 1st sem timetable
tests/20_edge_cases.sql  99 assertions
tests/30_race.sh         two heads approve competing requests at the same moment
tests/40_new_academic_building.sql  14 checks on the real building data
run_all.sh               builds a fresh DB and runs everything

```

## Setup checklist

Confirm these details with QCU before production. The building inventory includes provisional values, and the test fixtures contain sample records.

- **New Academic Building data** (search `VERIFY` in `data/01_new_academic_building.sql`):
  - Is the building on the San Bartolome campus?
  - Real seating capacities. The current ones are placeholders: 45 for lectures, 40 for com labs, 100 for the AVRs and the CPE center.
  - Equipment for each room. It's empty for now, so equipment filters skip these rooms.
  - What IL101 is used for. It's hidden from requests until you know.
  - Whether the Aux rooms are bookable.
  - Which department owns the Com Labs, the Robotics Lab and the ME/EE rooms, so the right head approves.
- Operating hours (06:00–21:00), the no-show grace (15 min), the escalation window (48 h), the minimum lead time (30 min) and the booking horizon (60 days). All except the hours are in `qcu_settings`. The hours are in `qcu_within_hours()`.
- **Routing.** Is the managing department the right approver for labs, and should events go to the Campus Admin or to a Facilities Head? Change the rules in `submit_room_request` and `qcu_can_approve`.
- **Combined or merged sections.** If the registrar exports two sections taught together as two rows in the same room, they will show up in `schedule_import_issues`. Import them as one schedule with a section like `SBCS-1A/1B`.
- **Sample data.** The people, colleges and room codes in `tests/10_seed_qcu.sql` are placeholders. Load the real Registrar/MIS and Facilities lists.
- `allow_time_travel` must stay `false` in production. The tests turn it on to simulate the clock.

---

<div align="center">

**ApruBa** · QCU CCS Hackathon · [Back to top](#apruba)

</div>
