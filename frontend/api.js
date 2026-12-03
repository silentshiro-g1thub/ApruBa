export const purposes = {
  MAKEUP_CLASS: 'Class make-up', EXAM: 'Exam', SEMINAR: 'Seminar',
  ORG_EVENT: 'Organization event', MEETING: 'Meeting', OTHER: 'Other',
};

export const manila = 'Asia/Manila';
export const dateKey = (date = new Date()) => new Intl.DateTimeFormat('en-CA', {
  timeZone: manila, year: 'numeric', month: '2-digit', day: '2-digit',
}).format(date);
export const tomorrow = () => dateKey(new Date(Date.now() + 86400000));
export const campusTime = (date, time) => new Date(date + 'T' + time + ':00+08:00').toISOString();

const scopes = {
  STUDENT: 'student', PROFESSOR: 'professor', FACILITIES: 'guard',
  DEPT_HEAD: 'head', DEAN: 'head', CAMPUS_ADMIN: 'head', REGISTRAR: 'student',
};

export function createLiveApi({ url, key }) {
  const base = url.replace(/\/$/, '');
  const sessionKey = 'apruba.session.' + base;
  let session = JSON.parse(sessionStorage.getItem(sessionKey) || 'null');
  let refreshing;

  function saveSession(value) {
    session = value && { ...value, expires_at: value.expires_at ?? Date.now() / 1000 + value.expires_in };
    if (session) sessionStorage.setItem(sessionKey, JSON.stringify(session));
    else sessionStorage.removeItem(sessionKey);
  }

  async function call(path, body, token) {
    const response = await fetch(base + path, {
      method: 'POST',
      headers: {
        apikey: key, 'Content-Type': 'application/json',
        ...(token ? { Authorization: 'Bearer ' + token } : {}),
      },
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    const data = await response.json().catch(() => null);
    if (!response.ok) {
      throw new Error(data?.details || data?.message || data?.msg || data?.error_description
        || 'Could not reach the QCU service (' + response.status + ').');
    }
    return data;
  }

  async function accessToken() {
    if (!session) throw new Error('Sign in to continue.');
    if (session.expires_at * 1000 > Date.now() + 30000) return session.access_token;
    if (!refreshing) {
      const previous = session;
      refreshing = call('/auth/v1/token?grant_type=refresh_token', { refresh_token: previous.refresh_token })
        .then(next => {
          if (session !== previous) throw new Error('Sign in to continue.');
          saveSession(next);
          return next.access_token;
        }).finally(() => { refreshing = null; });
    }
    return refreshing;
  }

  async function rpc(name, body = {}) {
    return call('/rest/v1/rpc/' + name, body, await accessToken());
  }

  async function profile() {
    const [user] = await rpc('get_my_profile');
    if (!user || !scopes[user.role]) throw new Error('Your QCU account has no supported room availability role.');
    return { id: user.id, name: user.full_name, identifier: user.employee_no,
      role: scopes[user.role], campus: user.campus_id };
  }

  const history = approval => rpc('get_room_request_history', { p_approval_history: approval });
  return {
    restore: () => session ? profile() : null,
    async signIn(values) {
      saveSession(await call('/auth/v1/token?grant_type=password', {
        email: values.email, password: values.password,
      }));
      try {
        return await profile();
      } catch (error) {
        saveSession(null);
        throw error;
      }
    },
    async signOut() {
      const token = session?.access_token;
      saveSession(null);
      if (token) await call('/auth/v1/logout?scope=local', undefined, token);
    },
    directory: () => rpc('get_room_directory'),
    async rooms({ building, floor, start, end, live }) {
      const [rooms, observations] = await Promise.all([
        rpc('get_qcu_room_statuses', {
          query_start: start, query_end: end, building_id: building, floor_filter: floor,
          include_non_requestable: true,
        }),
        live ? rpc('get_room_observations', { p_building: building }) : [],
      ]);
      const statuses = new Map(observations.map(row => [row.room_id, row]));
      return rooms.map(room => {
        const observed = statuses.get(room.room_id);
        return observed ? { ...room, observation: observed.status, expires_at: observed.expires_at } : room;
      });
    },
    observe: (id, status) => rpc('update_room_observation', { p_room: id, p_status: status }),
    submit: values => rpc('submit_room_request', values),
    myRequests: () => history(false),
    async approvalRequests() {
      const [pending, past] = await Promise.all([rpc('get_approval_queue'), history(true)]);
      return [...pending.map(request => ({ ...request, status: 'PENDING' })), ...past];
    },
    async approve(id) {
      const [result] = await rpc('approve_room_request', { p_request_id: id });
      return result?.message || 'Request reviewed.';
    },
    decline: (id, reason) => rpc('reject_room_request', { p_request_id: id, p_reason: reason }),
    cancel: id => rpc('cancel_room_request', { p_request_id: id }),
    checkIn: id => rpc('check_in_reservation', { p_request_id: id }),
  };
}

const buildings = [
  ['IK', 'IK Bautista'], ['KP', 'KP KorPhil'], ['NA', 'NA Academic'], ['BL', 'BL Belmonte'],
].map(([code, name]) => ({
  building_id: code, code, name, campus_id: 'SB', campus_name: 'QCU San Bartolome Campus',
  floor_count: 5, floors: [1, 2, 3, 4, 5],
}));
const demoRooms = buildings.flatMap(building => building.floors.flatMap(floor =>
  Array.from({ length: 6 }, (_, i) => {
    const code = building.code + '-' + floor + '0' + (i + 1);
    return {
      building_id: building.building_id, building: building.name, room_id: code, room_code: code,
      floor, floor_label: 'Floor ' + floor, room_type: 'LECTURE', capacity: i === 2 ? 30 : 40,
      capacity_verified: true,
    };
  })));

const demoKey = 'apruba.demo.data.v1';
const demoSessionKey = 'apruba.demo.session.v1';
const overlaps = (left, right) => left.starts_at < right.ends_at && right.starts_at < left.ends_at;
const hold = ['APPROVED', 'CHECKED_IN'];

function demoData() {
  const stored = localStorage.getItem(demoKey);
  if (stored) return JSON.parse(stored);
  const seeds = [
    ['IK-302', 'Class make-up', 'Prof. L. Santos', 'MAKEUP_CLASS', '09:00', '11:00', 'PENDING'],
    ['NA-104', 'Department meeting', 'Prof. M. Cruz', 'MEETING', '13:00', '15:00', 'PENDING'],
    ['BL-201', 'Seminar', 'Prof. R. Vega', 'SEMINAR', '08:00', '10:00', 'PENDING'],
    ['KP-303', 'Faculty workshop', 'Prof. M. Cruz', 'MEETING', '10:00', '11:00', 'APPROVED'],
    ['NA-203', 'Student orientation', 'Prof. R. Vega', 'ORG_EVENT', '13:00', '14:00', 'REJECTED'],
  ].map(([id, title, requester, purpose, start, end, status], i) => ({
    ...demoRooms.find(room => room.room_id === id), request_id: 'seed-' + i,
    title, requester, purpose, status, attendees: 24,
    starts_at: campusTime(tomorrow(), start), ends_at: campusTime(tomorrow(), end),
  }));
  const data = { requests: seeds, observations: {} };
  localStorage.setItem(demoKey, JSON.stringify(data));
  return data;
}

export function createDemoApi() {
  let user = JSON.parse(sessionStorage.getItem(demoSessionKey) || 'null');

  function change(role, update) {
    if (user?.role !== role) throw new Error('Switch to the appropriate demo role to continue.');
    const data = demoData();
    const result = update(data);
    localStorage.setItem(demoKey, JSON.stringify(data));
    return result;
  }

  function modifyRequest(role, id, statuses, update) {
    return change(role, data => {
      const request = data.requests.find(item => item.request_id === id);
      if (!request || !statuses.includes(request.status)
          || (role !== 'head' && request.requester_id !== user.id)) {
        throw new Error('This request is no longer eligible for the action.');
      }
      return update(request, data.requests);
    });
  }

  return {
    restore: () => user,
    signIn({ name, identifier, role }) {
      user = { id: role + ':' + identifier.toLowerCase(), name, identifier, role };
      sessionStorage.setItem(demoSessionKey, JSON.stringify(user));
      return user;
    },
    signOut() {
      user = null;
      sessionStorage.removeItem(demoSessionKey);
    },
    directory: () => buildings,
    rooms({ building, floor, start, end, live }) {
      const data = demoData();
      return demoRooms.filter(room => room.building_id === building && (floor === null || room.floor === floor))
        .map(room => {
          const booked = data.requests.find(request => request.room_id === room.room_id
            && hold.includes(request.status) && overlaps(request, { starts_at: start, ends_at: end }));
          const observed = data.observations[room.room_id];
          const sample = { 'IK-302': 'TAKEN', 'IK-303': 'EVENT', 'IK-306': 'TAKEN' }[room.room_id];
          const status = booked?.status === 'CHECKED_IN' ? 'TAKEN' : booked ? 'RESERVED' : 'AVAILABLE';
          const observation = live && (observed
            ? (Date.parse(observed.expires_at) > Date.now() ? observed.status : null)
            : sample);
          return { ...room, status, observation, can_request: status === 'AVAILABLE' };
        });
    },
    observe: (id, status) => change('guard', data => {
      data.observations[id] = { status, expires_at: new Date(Date.now() + 3600000).toISOString() };
    }),
    submit: values => change('professor', data => {
      const room = demoRooms.find(item => item.room_id === values.p_room);
      if (!room || values.p_attendees > room.capacity) throw new Error('Choose a room with enough seats.');
      const request = {
        ...room, request_id: crypto.randomUUID(), requester: user.name, requester_id: user.id,
        starts_at: values.p_start, ends_at: values.p_end, title: values.p_title, purpose: values.p_purpose,
        attendees: values.p_attendees, status: 'PENDING',
      };
      if (data.requests.some(item => item.room_id === room.room_id && overlaps(item, request)
          && (hold.includes(item.status) || (item.status === 'PENDING' && item.requester_id === user.id)))) {
        throw new Error('This time overlaps a reservation or one of your pending requests.');
      }
      data.requests.unshift(request);
      return request.request_id;
    }),
    myRequests: () => demoData().requests.filter(request => request.requester_id === user?.id),
    approvalRequests: () => demoData().requests.filter(request => request.status !== 'CANCELLED'
      && (request.status !== 'PENDING' || Date.parse(request.starts_at) > Date.now())),
    approve: id => modifyRequest('head', id, ['PENDING'], (request, all) => {
      if (Date.parse(request.starts_at) <= Date.now()) throw new Error('The request has already started.');
      const competing = all.filter(item => item.room_id === request.room_id && item !== request && overlaps(item, request));
      if (competing.some(item => hold.includes(item.status))) throw new Error('This room is already reserved for that time.');
      request.status = 'APPROVED';
      competing.filter(item => item.status === 'PENDING').forEach(item => { item.status = 'REJECTED_CONFLICT'; });
      return 'Request approved.';
    }),
    decline: (id, reason) => modifyRequest('head', id, ['PENDING'], request => {
      request.status = 'REJECTED';
      request.reason = reason;
    }),
    cancel: id => modifyRequest('professor', id, ['PENDING', 'APPROVED', 'NEEDS_REASSIGNMENT'], request => {
      request.status = 'CANCELLED';
    }),
    checkIn: id => modifyRequest('professor', id, ['APPROVED'], request => {
      if (Math.abs(Date.parse(request.starts_at) - Date.now()) > 900000) {
        throw new Error('Check-in is available within 15 minutes of the start time.');
      }
      request.status = 'CHECKED_IN';
      return request.status;
    }),
  };
}
