-- Apply after supabase/migration.sql. Commit the enum addition before provisioning students.
alter type qcu.user_role add value if not exists 'STUDENT';

create table if not exists qcu.room_observations (
  room_id uuid primary key references qcu.rooms(id),
  status text not null check (status in ('TAKEN', 'EVENT')),
  observed_by uuid not null references qcu.users(id),
  expires_at timestamptz not null
);

alter table qcu.room_observations enable row level security;
revoke all on qcu.room_observations from public, anon, authenticated;

create or replace function public.get_room_directory()
returns table (
  building_id uuid, code text, name text, campus_id uuid, campus_name text,
  floor_count int, floors int[])
language plpgsql stable security definer set search_path = qcu, pg_temp as $$
begin
  perform qcu.qcu_current_user_id();
  return query
  select b.id, b.code, b.name, c.id, c.name, b.floor_count,
         coalesce(array_agg(distinct r.floor order by r.floor)
           filter (where r.id is not null), '{}'::int[])
    from qcu.buildings b
    join qcu.campuses c on c.id = b.campus_id and c.deleted_at is null and c.is_active
    left join qcu.rooms r on r.building_id = b.id and r.deleted_at is null
                          and r.operational_status <> 'DECOMMISSIONED'
   where b.deleted_at is null and b.is_active
   group by b.id, c.id
   order by c.name, b.name, b.code;
end $$;

create or replace function public.get_room_observations(p_building uuid)
returns table (room_id uuid, status text, expires_at timestamptz)
language plpgsql stable security definer set search_path = qcu, pg_temp as $$
begin
  perform qcu.qcu_current_user_id();
  return query
  select o.room_id, o.status, o.expires_at
    from qcu.room_observations o
    join qcu.rooms r on r.id = o.room_id
   where r.building_id = p_building and o.expires_at > qcu.qcu_now();
end $$;

create or replace function public.update_room_observation(p_room uuid, p_status text)
returns void
language plpgsql security definer set search_path = qcu, pg_temp as $$
declare
  actor qcu.users;
begin
  select * into actor from qcu.users where id = qcu.qcu_current_user_id();
  if actor.role not in ('FACILITIES', 'CAMPUS_ADMIN') then
    perform qcu.qcu_raise('QC403', 'ROLE_CANNOT_UPDATE_ROOM', 'Only Facilities staff and Campus Admins can update room status.');
  end if;
  if p_status is null or p_status not in ('AVAILABLE', 'TAKEN', 'EVENT') then
    perform qcu.qcu_raise('QC422', 'INVALID_ROOM_OBSERVATION');
  end if;
  perform qcu.qcu_lock_room(p_room);
  if not exists (
    select 1 from qcu.rooms r
      join qcu.buildings b on b.id = r.building_id and b.deleted_at is null and b.is_active
      join qcu.campuses c on c.id = r.campus_id and c.deleted_at is null and c.is_active
     where r.id = p_room and r.campus_id = actor.campus_id
       and r.deleted_at is null and r.operational_status = 'ACTIVE'
  ) then
    perform qcu.qcu_raise('QC403', 'ROOM_OUTSIDE_UPDATE_SCOPE', 'Choose an active room on your assigned campus.');
  end if;
  if p_status = 'AVAILABLE' then
    delete from qcu.room_observations where room_id = p_room;
  else
    insert into qcu.room_observations (room_id, status, observed_by, expires_at)
    values (p_room, p_status, actor.id, qcu.qcu_now() + interval '1 hour')
    on conflict (room_id) do update set status = excluded.status,
      observed_by = excluded.observed_by, expires_at = excluded.expires_at;
  end if;
end $$;

create or replace function public.get_room_request_history(p_approval_history boolean default false)
returns table (
  request_id uuid, room_id uuid, room_code text, building text, floor int,
  starts_at timestamptz, ends_at timestamptz, requester text, purpose qcu.request_purpose,
  title text, attendees int, status qcu.request_status)
language plpgsql stable security definer set search_path = qcu, pg_temp as $$
declare
  actor_id uuid := qcu.qcu_current_user_id();
begin
  return query
  select b.id, r.id, r.room_code, bd.name, r.floor, lower(b.time_slot), upper(b.time_slot),
         u.full_name, b.purpose, b.title, b.expected_attendees, b.status
    from qcu.room_bookings_and_requests b
    join qcu.rooms r on r.id = b.room_id
    join qcu.buildings bd on bd.id = r.building_id
    join qcu.users u on u.id = b.requester_id
   where b.source = 'ROOM_REQUEST'
     and (
       (not p_approval_history and b.requester_id = actor_id)
       or (p_approval_history and b.status in
         ('APPROVED', 'CHECKED_IN', 'COMPLETED', 'NO_SHOW', 'REJECTED', 'REJECTED_CONFLICT')
         and qcu.qcu_can_approve(actor_id, b))
     )
   order by lower(b.time_slot) desc, b.id;
end $$;

revoke all on function public.get_room_directory(), public.get_room_observations(uuid),
  public.update_room_observation(uuid, text), public.get_room_request_history(boolean)
from public, anon;

grant execute on function public.get_room_directory(), public.get_room_observations(uuid),
  public.update_room_observation(uuid, text), public.get_room_request_history(boolean)
to authenticated;
