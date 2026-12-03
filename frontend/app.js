import { campusTime, createDemoApi, createLiveApi, dateKey, manila, purposes, tomorrow } from './api.js';

const app = document.querySelector('#app');
const dialog = document.querySelector('#dialog');
const notice = document.querySelector('#notice');
const icons = {
  student: '<path d="m2 9 10-5 10 5-10 5zM6 11v5c3 3 9 3 12 0v-5m4-2v6"/>',
  professor: '<path d="M10 4h12v11h-6M16 11l-3 3H8c-3 0-5 2-5 5v1h8v-5"/><circle cx="7" cy="8" r="3"/>',
  guard: '<path d="M12 22s8-4 8-11V5l-8-3-8 3v6c0 7 8 11 8 11z"/><path d="m12 7 1.5 3h3l-2.5 2 1 3-3-2-3 2 1-3-2.5-2h3z"/>',
  head: '<circle cx="12" cy="7" r="3"/><path d="M6 20v-2a6 6 0 0 1 12 0v2zM4 12a3 3 0 0 1 0-6m16 6a3 3 0 0 0 0-6M5 14a4 4 0 0 0-3 4v1m17-5a4 4 0 0 1 3 4v1"/>',
  building: '<path d="M3 21h18M5 21V9h4V4h6v5h4v12M9 21V9m6 12V9m-3-2v1m0 3v1m0 3v1m0 3v2"/>',
  map: '<path d="m3 6 6-3 6 3 6-3v15l-6 3-6-3-6 3zM9 3v15m6-12v15"/>',
  search: '<circle cx="10.5" cy="10.5" r="6.5"/><path d="m16 16 5 5"/>',
  calendar: '<rect x="3" y="5" width="18" height="16" rx="2"/><path d="M3 10h18M8 3v4m8-4v4m-8 7h2m4 0h2m-8 3h2"/>',
  profile: '<circle cx="12" cy="7" r="4"/><path d="M4 21v-2c0-4 4-6 8-6s8 2 8 6v2"/>',
  report: '<path d="M3 21h18M6 17v-5m6 5V4m6 13V8"/>',
  signin: '<path d="M11 4h8a2 2 0 0 1 2 2v12a2 2 0 0 1-2 2h-8m-8-8h12m-4-4 4 4-4 4"/>',
  chevron: '<path d="m9 6 6 6-6 6"/>',
  close: '<path d="m6 6 12 12M18 6 6 18"/>',
  refresh: '<path d="M20 10a8 8 0 1 0-1.6 7M20 4v6h-6"/>',
  id: '<rect x="2" y="5" width="20" height="14" rx="2"/><circle cx="8" cy="10" r="2"/><path d="M5 16c0-3 6-3 6 0m3-6h4m-4 4h4"/>',
};
const icon = name => `<svg aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">${icons[name] || ''}</svg>`;
const esc = value => String(value ?? '').replace(/[&<>"']/g, char =>
  ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[char]);

const roles = {
  student: { label: 'Student', title: 'Room Directory', icon: 'map', view: 'rooms', description: 'Browse campus buildings and see which rooms are available.' },
  professor: { label: 'Professor', title: 'Search & Request Room', icon: 'search', view: 'rooms', description: 'Find a room for your schedule and submit a request for approval.' },
  guard: { label: 'Guard', title: 'Update Room Status', icon: 'map', view: 'rooms', description: 'Select a room and report its current occupancy.' },
  head: { label: 'Head', title: 'Requests Hub', icon: 'calendar', view: 'approvals', description: 'Review and decide room requests within your approval scope.' },
};
const statusLabels = {
  AVAILABLE: 'Available', TAKEN: 'In Use', EVENT: 'Event', RESERVED: 'Reserved',
  MAINTENANCE: 'Maintenance', CLOSED: 'Closed', PENDING: 'Pending', APPROVED: 'Approved',
  REJECTED: 'Declined', REJECTED_CONFLICT: 'Declined · Conflict', CHECKED_IN: 'Checked In',
  CANCELLED: 'Cancelled', COMPLETED: 'Completed', NO_SHOW: 'No Show', EXPIRED: 'Expired',
  NEEDS_REASSIGNMENT: 'Needs Reassignment',
};
const decisionTabs = { PENDING: 'Pending', APPROVED: 'Approved', REJECTED: 'Declined' };
const approved = ['APPROVED', 'CHECKED_IN', 'COMPLETED', 'NO_SHOW'];
const declined = ['REJECTED', 'REJECTED_CONFLICT'];
const initialFilters = () => ({ search: '', date: '', start: '09:00', end: '10:00', capacity: '', purpose: '' });
const badge = status => `<span class="badge ${esc(status.toLowerCase())}">${esc(statusLabels[status] || status)}</span>`;
const section = (title, glyph) => `<h2 class="section-title"><span>${glyph ? icon(glyph) : ''}${esc(title)}</span></h2>`;
const dateFormat = new Intl.DateTimeFormat('en-PH', { timeZone: manila, dateStyle: 'medium' });
const timeFormat = new Intl.DateTimeFormat('en-PH', { timeZone: manila, hour: 'numeric', minute: '2-digit' });

let api;
let demo;
let user;
let view;
let buildingId;
let floor;
let roomId;
let decision = 'PENDING';
let filters = initialFilters();
let buildings = [];
let rooms = [];
let requests = [];
let loading = false;
let loadError = '';
let revision = 0;
let noticeTimer;

function toast(message) {
  clearTimeout(noticeTimer);
  notice.textContent = message;
  notice.classList.add('visible');
  noticeTimer = setTimeout(() => notice.classList.remove('visible'), 5500);
}

function masthead() {
  return `<div class="masthead"><div class="mast-inner">
    <div class="brand"><span class="brand-name">ApruBa?</span><span class="brand-caption">Campus Room Availability</span></div>
    <div class="mast-right">${demo ? '<span class="demo-tag">Demo mode</span>' : ''}<span class="qcu">QCU</span></div>
  </div></div>`;
}

function signInScreen() {
  return `${masthead()}<main class="login-layout">
    <section class="intro">
      <div class="intro-content">
        <p class="campus-label">Quezon City University</p>
        <h1>Campus Room <br>Availability</h1>
        <p>Find an open room, view floor maps, or manage room requests across QCU.</p>
      </div>
      <div class="illustration" aria-hidden="true">
        <div class="blueprint">
          <span class="stairs"></span>
          <div class="plan-row"><i></i><i></i><i></i></div>
          <div class="plan-hall"></div>
          <div class="plan-row"><i></i><i></i><i></i></div>
        </div>
      </div>
    </section>
    <section class="login-card">
      ${section('Sign In', 'signin')}
      <p>${demo ? 'Choose a role and enter any demo name and ID.' : 'Sign in with your linked QCU account.'}</p>
      <form id="signin-form">
        ${demo ? `<label>Full Name<span class="input-icon">${icon('profile')}<input name="name" autocomplete="name" placeholder="Enter your full name" maxlength="100" required></span></label>
          <label>QCU ID<span class="input-icon">${icon('id')}<input name="identifier" placeholder="Enter your ID" maxlength="60" required></span></label>
          <fieldset><legend>Select Your Role</legend><div class="role-grid">
            ${Object.entries(roles).map(([key, role], i) => `<label class="role-choice">
              <input type="radio" name="role" value="${key}" ${i === 0 ? 'checked' : ''}>
              <span>${icon(key)}${role.label}</span>
            </label>`).join('')}
          </div></fieldset>` : `<label>QCU Email<input name="email" type="email" autocomplete="username" required></label>
          <label>Password<input name="password" type="password" autocomplete="current-password" required></label>`}
        <p class="form-error" role="alert"></p>
        <button class="button primary full" type="submit">${icon('signin')} Sign In</button>
      </form>
    </section>
  </main>`;
}

function activeBuilding() {
  return buildings.find(building => building.building_id === buildingId);
}

function floorOptions(building) {
  const declared = Array.from({ length: building.floor_count }, (_, index) => index + 1);
  return [...new Set([...declared, ...(building.floors || [])])].sort((a, b) => a - b);
}

function changeBuilding(id) {
  buildingId = id;
  const building = activeBuilding();
  floor = demo && id === 'IK' ? 3 : (building?.floors[0] ?? (building ? 1 : null));
  roomId = null;
}

function buildingLabel(building) {
  return building.name.startsWith(building.code + ' ') ? building.name : building.code + ' · ' + building.name;
}

function setContent() {
  if (!user) {
    app.innerHTML = signInScreen();
    return;
  }
  const role = roles[user.role];
  const tabs = [
    [role.view, { student: 'Map', professor: 'Search', guard: 'Map', head: 'Requests' }[user.role], role.icon],
    ...(user.role === 'professor' ? [['mine', 'My Requests', 'calendar']] : []),
    ...(user.role === 'head' ? [['reports', 'Reports', 'report']] : []),
    ['profile', 'Profile', 'profile'],
  ];
  const heading = { mine: 'My Requests', profile: 'Your Profile', reports: 'Request Reports' }[view] || role.title;
  app.innerHTML = `${masthead()}
    <nav class="navigation" aria-label="Main navigation"><div class="nav-inner">${tabs.map(([id, title, glyph]) =>
      `<button type="button" data-view="${id}" ${id === view ? 'aria-current="page"' : ''}>${icon(glyph)}${title}</button>`
    ).join('')}</div></nav>
    <main class="workspace">
      <header class="role-banner"><div class="banner-icon">${icon(user.role)}</div>
        <div><p>${role.label}</p><h1>${heading}</h1></div>
      </header>
      ${role.view === view ? `<p class="page-description">${role.description}</p>` : ''}
      <div id="view-content"></div>
    </main>`;
  renderView();
}

function renderView() {
  const target = document.querySelector('#view-content');
  if (!target) return;
  const focused = document.activeElement;
  const focusKey = target.contains(focused)
    && (focused.id ? ['id', focused.id] : Object.entries(focused.dataset)[0]);
  if (view === 'rooms') target.innerHTML = roomScreen();
  else if (view === 'profile') target.innerHTML = profileScreen();
  else if (view === 'reports') target.innerHTML = reportsScreen();
  else target.innerHTML = requestScreen();
  if (focusKey) {
    const [attribute, value] = focusKey;
    const selector = attribute === 'id' ? '#' + CSS.escape(value)
      : '[data-' + attribute + '="' + CSS.escape(value) + '"]';
    target.querySelector(selector)?.focus({ preventScroll: true });
  }
}

function progress() {
  if (loading) return '<p class="empty" role="status">Loading…</p>';
  if (loadError) return `<div class="empty" role="alert"><p>${esc(loadError)}</p><button class="button outline" data-action="retry">Try Again</button></div>`;
  return '';
}

function displayStatus(room) {
  return room.status === 'AVAILABLE' ? (room.observation || 'AVAILABLE') : room.status;
}

function locationControl() {
  if (user.role !== 'student') {
    return `<label>Building<select id="building">${buildings.map(item =>
      `<option value="${esc(item.building_id)}" ${item.building_id === buildingId ? 'selected' : ''}>
        ${esc(buildingLabel(item))}${demo ? '' : ' · ' + esc(item.campus_name)}
      </option>`).join('')}</select></label>`;
  }
  return `<div class="building-list">${buildings.map(item => `<button type="button" data-building="${esc(item.building_id)}"
    aria-pressed="${item.building_id === buildingId}">${icon('building')}<strong>${esc(item.code)}</strong>
    <span>${esc(item.name)}${demo ? '' : `<small>${esc(item.campus_name)}</small>`}</span>${icon('chevron')}</button>`).join('')}</div>`;
}

function floorTabs(building) {
  if (!building) return '';
  return `<div class="floor-tabs" aria-label="Floor">${[
    ...(user.role === 'professor' ? [null] : []), ...floorOptions(building),
  ].map(item => `<button type="button" data-floor="${item ?? 'all'}" aria-pressed="${floor === item}">
    ${item === null ? 'All Floors' : item === 0 ? 'Ground' : 'F' + item}
  </button>`).join('')}</div>`;
}

function options(values, selected) {
  return Object.entries(values).map(([value, label]) => `<option value="${esc(value)}" ${value === selected ? 'selected' : ''}>${esc(label)}</option>`).join('');
}

function searchControls() {
  return `<label>Room Search<span class="input-icon">${icon('search')}<input id="room-search" type="search" value="${esc(filters.search)}" placeholder="Room code or name"></span></label>
    ${locationControl()}
    <label>Date <small>Manila time</small><input id="search-date" type="date" min="${dateKey()}" value="${esc(filters.date)}"></label>
    ${filters.date ? `<div class="field-grid time-fields"><label>From<input id="search-start" type="time" value="${esc(filters.start)}" required></label>
      <label>To<input id="search-end" type="time" value="${esc(filters.end)}" required></label></div>` : ''}
    <div class="field-grid">
      <label>Min. Capacity<input id="search-capacity" type="number" min="1" max="2000" placeholder="Any" value="${esc(filters.capacity)}"></label>
      <label>Request Purpose<select id="search-purpose"><option value="">Select purpose</option>${options(purposes, filters.purpose)}</select></label>
    </div>
    <button class="button navy full" type="button" data-view="mine">${icon('calendar')} My Requests</button>`;
}

function roomScreen() {
  const building = activeBuilding();
  if (!building) return `<section class="panel">${section('Campus Buildings', 'building')}${progress() || '<p class="empty">No active buildings are listed.</p>'}</section>`;
  const professor = user.role === 'professor';
  return `<div class="room-layout">
    <aside class="panel controls">${section(professor ? 'Find a Room' : 'Select Location', professor ? 'search' : 'building')}
    ${professor ? searchControls() : locationControl()}</aside>
    <section class="panel room-panel">
      ${section(professor ? building.name : 'Floor Map · ' + building.name, professor ? 'building' : 'map')}
      <div class="room-toolbar">${floorTabs(building)}
        <button type="button" class="icon-button refresh" data-action="retry" aria-label="Refresh room availability"
          title="Refresh room availability" ${loading ? 'disabled' : ''}>${icon('refresh')}</button></div>
      <div id="room-results">${roomResults()}</div>
    </section>
  </div>`;
}

function filteredRooms() {
  const query = filters.search.trim().toLowerCase();
  return rooms.filter(room => room.capacity >= Number(filters.capacity)
    && (room.room_code + ' ' + (room.display_name || '')).toLowerCase().includes(query));
}

function roomTable(rows) {
  const chosen = rows.find(room => room.room_id === roomId);
  return `<div class="room-table-wrap"><table class="room-table">
    <thead><tr><th scope="col">Room</th><th scope="col">Capacity</th><th scope="col">Status</th></tr></thead>
    <tbody>${rows.map(room => `<tr class="${room.room_id === roomId ? 'selected' : ''}">
      <td><button type="button" class="table-room" data-room="${esc(room.room_id)}"
        aria-pressed="${room.room_id === roomId}"><strong>${esc(room.room_code)}</strong>
        ${room.display_name ? `<small>${esc(room.display_name)}</small>` : ''}</button></td>
      <td>${room.capacity}${room.capacity_verified ? '' : '<small>Unverified</small>'}</td><td>${badge(displayStatus(room))}</td>
    </tr>`).join('')}</tbody></table></div>
    <div class="room-footer"><span>${chosen ? `Selected <strong>${esc(chosen.room_code)}</strong>` : 'Select a room to request it.'}</span>
      <button class="button primary" data-action="request" ${chosen?.can_request && displayStatus(chosen) === 'AVAILABLE' ? '' : 'disabled'}>
        ${icon('calendar')} Request Room</button></div>`;
}

function floorMap(rows) {
  const room = rows.find(item => item.room_id === roomId);
  const renderRow = list => `<div class="plan-row">${list.map(item => `<button type="button"
    class="map-room ${esc(displayStatus(item).toLowerCase())}" data-room="${esc(item.room_id)}" aria-pressed="${item.room_id === roomId}"
    aria-label="${esc(item.room_code + ' ' + statusLabels[displayStatus(item)])}"><strong>${esc(item.room_code)}</strong>
    ${item.display_name ? `<small>${esc(item.display_name)}</small>` : ''}</button>`).join('')}</div>`;
  const mid = Math.ceil(rows.length / 2);
  return `<div class="map-title"><strong>Floor ${floor}</strong><span>Schematic layout</span></div>
    <div class="blueprint"><span class="stairs" aria-hidden="true"></span>${renderRow(rows.slice(0, mid))}
      ${rows.length > 1 ? `<div class="plan-hall" aria-hidden="true"></div>${renderRow(rows.slice(mid))}` : ''}
    </div>
    <div class="legend">${[...new Set(['AVAILABLE', 'TAKEN', 'EVENT', ...rows.map(displayStatus)])].map(status =>
      `<span class="${status.toLowerCase()}"><i></i>${statusLabels[status]}</span>`).join('')}</div>
    ${room ? selectedRoom(room) : '<p class="muted room-hint">Select a room to view its details.</p>'}`;
}

function selectedRoom(room) {
  const canUpdate = user.role === 'guard' && (demo || user.campus === activeBuilding().campus_id)
    && room.status !== 'MAINTENANCE';
  const status = displayStatus(room);
  return `<div class="selected-room">
    <div class="selected-summary"><div><span>Selected Room</span><h3>${esc(room.room_code)}</h3>
      ${room.display_name ? `<p>${esc(room.display_name)}</p>` : ''}
      <p>${room.capacity} seats${room.capacity_verified ? '' : ' · Capacity unverified'}</p></div>${badge(status)}</div>
    ${canUpdate ? `<form id="status-form">
      <fieldset><legend>Change Status</legend><div class="status-options">
      ${['AVAILABLE', 'TAKEN', 'EVENT'].map(value =>
        `<label class="${value.toLowerCase()}"><input type="radio" name="status" value="${value}" required
          ${(room.observation || 'AVAILABLE') === value ? 'checked' : ''}>${statusLabels[value]}</label>`).join('')}
      </div></fieldset>
      <p class="muted">In Use and Event reports expire after one hour. Scheduled bookings still determine reservations.</p>
      <p class="form-error" role="alert"></p><button type="submit" class="button primary">Update Status</button>
    </form>` : ''}
  </div>`;
}

function roomResults() {
  const professor = user.role === 'professor';
  const rows = professor ? filteredRooms() : rooms;
  return progress() || (!rows.length
    ? '<p class="empty">No rooms match this selection.</p>'
    : professor ? roomTable(rows) : floorMap(rows));
}

function approvalGroups() {
  return {
    PENDING: requests.filter(item => item.status === 'PENDING'),
    APPROVED: requests.filter(item => approved.includes(item.status)),
    REJECTED: requests.filter(item => declined.includes(item.status)),
  };
}

function requestScreen() {
  if (loading || loadError) return `<section class="panel">${progress()}</section>`;
  const hub = view === 'approvals';
  const groups = approvalGroups();
  const list = hub ? groups[decision] : requests;
  return `<section class="requests-panel">
    ${hub ? `<div class="decision-tabs" aria-label="Request status">${Object.entries(decisionTabs).map(([key, title]) =>
      `<button type="button" data-decision="${key}" aria-pressed="${decision === key}">${title} <span>${groups[key].length}</span></button>`
    ).join('')}</div>` : ''}
    <div class="requests-list">${list.length ? list.map(requestCard).join('') : '<p class="empty">No requests to show.</p>'}</div>
  </section>`;
}

function requestCard(request) {
  const canDecide = view === 'approvals' && request.status === 'PENDING';
  const canCancel = view === 'mine' && ['PENDING', 'APPROVED', 'NEEDS_REASSIGNMENT'].includes(request.status);
  const canCheckIn = view === 'mine' && request.status === 'APPROVED'
    && Math.abs(Date.parse(request.starts_at) - Date.now()) < 900000;
  const id = esc(request.request_id);
  return `<article class="request-card">
    <div class="request-top"><div><h2>${icon('building')}${esc(request.room_code)}</h2>
      <p>${esc(request.building)}${request.floor !== undefined ? ' · F' + request.floor : ''}</p></div>${badge(request.status)}</div>
    <ul class="request-meta">
      <li>${icon('calendar')}<span>${dateFormat.format(new Date(request.starts_at))} · ${timeFormat.format(new Date(request.starts_at))}–${timeFormat.format(new Date(request.ends_at))}</span></li>
      <li>${icon('profile')}<span>${esc(request.requester)}</span></li>
      <li>${icon('id')}<span>${esc(request.title)} · ${esc(purposes[request.purpose])}</span></li>
    </ul>
    ${canDecide || canCancel || canCheckIn ? `<div class="request-actions">
      ${canDecide ? `<button class="button primary" data-action="approve" data-id="${id}">Approve</button>
        <button class="button outline" data-action="decline" data-id="${id}">Decline</button>` : ''}
      ${canCheckIn ? `<button class="button primary" data-action="check-in" data-id="${id}">Check In</button>` : ''}
      ${canCancel ? `<button class="button outline" data-action="cancel" data-id="${id}">Cancel Request</button>` : ''}
    </div>` : ''}
  </article>`;
}

function reportsScreen() {
  const groups = approvalGroups();
  return `<section class="panel">${section('Requests by Status', 'report')}${progress() ||
    `<div class="report-grid">${Object.entries(decisionTabs).map(([key, title]) => `<button type="button" data-report="${key}">
      <span>${title}</span><strong>${groups[key].length}</strong></button>`).join('')}</div>`}</section>`;
}

function profileScreen() {
  return `<section class="panel profile-panel">${section('Account', 'profile')}
    <dl><dt>Full Name</dt><dd>${esc(user.name)}</dd><dt>QCU ID</dt><dd>${esc(user.identifier)}</dd>
    <dt>Role</dt><dd>${roles[user.role].label}</dd></dl>
    <button class="button outline" data-action="signout">Sign Out</button>${demo ? '<p class="muted">Sign in again to switch demo roles.</p>' : ''}
  </section>`;
}

async function loadView() {
  const job = ++revision;
  loading = true;
  loadError = '';
  renderView();
  try {
    if (view === 'rooms') {
      if (!buildings.length) {
        const directory = await api.directory();
        if (job !== revision) return;
        buildings = directory;
        changeBuilding((buildings.find(item => item.campus_id === user.campus) || buildings[0])?.building_id);
      }
      if (!buildingId) {
        rooms = [];
        return;
      }
      const now = new Date();
      if (filters.date && (!filters.start || !filters.end || filters.end <= filters.start)) {
        throw new Error('Choose a time range with an end after the start.');
      }
      const start = filters.date ? campusTime(filters.date, filters.start) : now.toISOString();
      const end = filters.date ? campusTime(filters.date, filters.end) : new Date(+now + 1000).toISOString();
      const data = await api.rooms({ building: buildingId, floor, start, end, live: !filters.date });
      if (job === revision) rooms = data;
    } else if (view === 'approvals' || view === 'reports' || view === 'mine') {
      const data = await (view === 'mine' ? api.myRequests() : api.approvalRequests());
      if (job === revision) requests = data;
    }
  } catch (error) {
    if (job === revision) loadError = error.message;
  } finally {
    if (job === revision) {
      loading = false;
      renderView();
    }
  }
}

function navigate(target) {
  view = target;
  rooms = [];
  requests = [];
  setContent();
  void loadView();
}

function openDialog(title, body) {
  dialog.innerHTML = `<div class="dialog-heading"><h2 id="dialog-title">${esc(title)}</h2>
    <button type="button" class="icon-button" data-action="close" aria-label="Close">${icon('close')}</button></div>${body}`;
  dialog.setAttribute('aria-labelledby', 'dialog-title');
  dialog.showModal();
}

function openRequest() {
  const room = rooms.find(item => item.room_id === roomId);
  if (!room?.can_request) return;
  openDialog('Request ' + room.room_code, `<form id="request-form">
    <p class="muted">${esc(room.building)} · Floor ${room.floor} · ${room.capacity} seats · Manila time</p>
    <label>Request Title<input name="title" maxlength="150" required></label>
    <label>Purpose<select name="purpose" required><option value="">Select purpose</option>${options(purposes, filters.purpose)}</select></label>
    <label>Date<input name="date" type="date" value="${esc(filters.date || tomorrow())}" min="${dateKey()}" required></label>
    <div class="field-grid"><label>Start Time<input name="start" type="time" value="${esc(filters.start)}" required></label>
      <label>End Time<input name="end" type="time" value="${esc(filters.end)}" required></label></div>
    <label>Attendees<input name="attendees" type="number" min="1" max="${room.capacity}" value="${Math.max(1, Number(filters.capacity))}" required></label>
    <label class="inline"><input type="checkbox" name="special"> Special event (routes to Campus Admin)</label>
    <p class="form-error" role="alert"></p><button class="button primary full" type="submit">Submit Request</button>
  </form>`);
}

function openDecision(action, id) {
  const request = requests.find(item => item.request_id === id);
  if (!request) return;
  const labels = { approve: 'Approve', decline: 'Decline', cancel: 'Cancel', 'check-in': 'Check In' };
  openDialog(labels[action] + (action === 'check-in' ? '' : ' Request'), `<form id="decision-form"
    data-action="${esc(action)}" data-id="${esc(id)}">
    <p><strong>${esc(request.room_code)}</strong> · ${esc(request.title)}</p>
    ${action === 'decline' ? '<label>Reason<textarea name="reason" rows="3" required></textarea></label>' : ''}
    <p class="form-error" role="alert"></p><button class="button primary full" type="submit">${labels[action]}</button>
  </form>`);
}

async function onSubmit(event) {
  const form = event.target;
  event.preventDefault();
  const button = form.querySelector('button[type="submit"]');
  if (button.disabled) return;
  const errorLine = form.querySelector('.form-error');
  const values = Object.fromEntries([...new FormData(form)].map(([key, value]) => [key, key === 'password' ? value : value.trim()]));
  button.disabled = true;
  errorLine.textContent = '';
  try {
    if (form.id === 'signin-form') {
      if (demo && (!values.name || !values.identifier)) throw new Error('Enter a name and ID.');
      user = await api.signIn(values);
      navigate(roles[user.role].view);
    } else if (form.id === 'status-form') {
      await api.observe(roomId, values.status);
      toast('Room status updated.');
      await loadView();
    } else if (form.id === 'request-form') {
      const start = campusTime(values.date, values.start);
      const end = campusTime(values.date, values.end);
      if (!values.title || end <= start || Date.parse(start) <= Date.now()) {
        throw new Error('Enter a title and a future time range with an end after the start.');
      }
      await api.submit({ p_room: roomId, p_start: start, p_end: end, p_purpose: values.purpose,
        p_title: values.title, p_attendees: Number(values.attendees), p_special_event: Boolean(values.special) });
      dialog.close();
      toast('Room request submitted for approval.');
      navigate('mine');
    } else if (form.id === 'decision-form') {
      const { action, id } = form.dataset;
      if (action === 'decline' && !values.reason) throw new Error('Enter a reason for declining.');
      const message = await ({
        approve: () => api.approve(id), decline: () => api.decline(id, values.reason),
        cancel: () => api.cancel(id), 'check-in': () => api.checkIn(id),
      })[action]();
      dialog.close();
      toast(action === 'approve' ? message : statusLabels[message] || 'Request updated.');
      await loadView();
    }
  } catch (error) {
    errorLine.textContent = error.message;
  } finally {
    button.disabled = false;
  }
}

document.addEventListener('submit', onSubmit);
dialog.addEventListener('cancel', event => {
  if (dialog.querySelector('button[type="submit"]:disabled')) event.preventDefault();
});
document.addEventListener('click', async event => {
  const button = event.target.closest('button');
  if (!button) return;
  const { view: target, building, floor: nextFloor, room, decision: tab, report, action, id } = button.dataset;
  if (target) {
    if (target !== view) navigate(target);
  } else if (building) {
    if (building !== buildingId) {
      changeBuilding(building);
      await loadView();
    }
  } else if (nextFloor) {
    const selectedFloor = nextFloor === 'all' ? null : Number(nextFloor);
    if (selectedFloor !== floor) {
      floor = selectedFloor;
      roomId = null;
      await loadView();
    }
  } else if (room) {
    roomId = room;
    document.querySelector('#room-results').innerHTML = roomResults();
    [...document.querySelectorAll('[data-room]')].find(item => item.dataset.room === room)?.focus();
  } else if (tab) {
    decision = tab;
    renderView();
    document.querySelector(`[data-decision="${tab}"]`)?.focus();
  } else if (report) {
    decision = report;
    navigate('approvals');
  } else if (action === 'retry') {
    await loadView();
  } else if (action === 'close') {
    if (!dialog.querySelector('button[type="submit"]:disabled')) dialog.close();
  } else if (action === 'signout') {
    user = null;
    ++revision;
    buildings = [];
    decision = 'PENDING';
    filters = initialFilters();
    try { await api.signOut(); } catch (error) { toast(error.message); }
    setContent();
  } else if (action === 'request') {
    openRequest();
  } else if (id) {
    openDecision(action, id);
  }
});

document.addEventListener('input', event => {
  const input = event.target;
  if (input.id === 'room-search' || input.id === 'search-capacity') {
    filters[input.id === 'room-search' ? 'search' : 'capacity'] = input.value;
    document.querySelector('#room-results').innerHTML = roomResults();
  }
});

document.addEventListener('change', event => {
  const input = event.target;
  const dateFields = { 'search-date': 'date', 'search-start': 'start', 'search-end': 'end' };
  if (input.id === 'building') {
    changeBuilding(input.value);
    void loadView();
  } else if (Object.hasOwn(dateFields, input.id)) {
    filters[dateFields[input.id]] = input.value;
    void loadView();
  } else if (input.id === 'search-purpose') {
    filters.purpose = input.value;
  }
});

async function initialize() {
  let config;
  try {
    const response = await fetch('./config.json');
    if (response.ok) config = await response.json();
    else if (response.status !== 404) throw new Error('The app configuration could not be loaded.');
  } catch (error) {
    app.innerHTML = `<p class="boot" role="alert">${esc(error.message)}</p>`;
    return;
  }
  demo = !(config?.url && config?.key);
  api = demo ? createDemoApi() : createLiveApi(config);
  try {
    user = await api.restore();
  } catch (error) {
    toast(error.message);
  }
  if (user) navigate(roles[user.role].view);
  else setContent();
}

void initialize();
