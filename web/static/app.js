// Pwnbox dashboard. Polls one snapshot, renders it, and sends confirmed actions.
const $ = id => document.getElementById(id);
const el = (tag, props = {}, ...children) => {
  const node = Object.assign(document.createElement(tag), props);
  node.append(...children);
  return node;
};

const PCS = { main: 'Main PC', kali: 'Kali PC' };
const OS = { WINDOWS: 'Windows 11', UBUNTU: 'Ubuntu', KALI: 'Kali Linux' };
// What each action is called while it runs, and what the confirm dialog says.
const ACTIONS = {
  'main-windows': { doing: 'Starting Windows', target: 'WINDOWS', go: 'Start Windows' },
  'main-ubuntu': { doing: 'Starting Ubuntu', target: 'UBUNTU', go: 'Start Ubuntu' },
  'main-restart': { doing: 'Restarting', target: null, go: 'Restart' },
  'main-off': { doing: 'Shutting down', target: 'OFF', go: 'Shut down' },
  'kali-on': { doing: 'Starting Kali', target: 'KALI', go: 'Turn on' },
  'kali-restart': { doing: 'Restarting', target: null, go: 'Restart' },
  'kali-off': { doing: 'Shutting down', target: 'OFF', go: 'Shut down' },
};

let csrf = '', snapshot = null, timer = 0, polling = false, pending = null, scene = null, jobsShown = '';
const running = state => state in OS;
const number = new Intl.NumberFormat('en', { maximumFractionDigits: 1 });
const gib = bytes => number.format(bytes / 1024 ** 3);
const isNumber = value => typeof value === 'number' && Number.isFinite(value);

async function api(path, data) {
  const response = await fetch(path, {
    method: data === undefined ? 'GET' : 'POST', credentials: 'same-origin',
    headers: data === undefined ? {} : { 'Content-Type': 'application/json', 'X-CSRF-Token': csrf },
    body: data === undefined ? undefined : JSON.stringify(data), signal: AbortSignal.timeout(10000),
  });
  const result = await response.json();
  if (!response.ok) {
    if (response.status === 401 && path !== '/api/login') showLogin();
    throw new Error(result.error || 'The request failed.');
  }
  return result;
}

function toast(message) {
  $('toast').textContent = message;
  $('toast').hidden = false;
  clearTimeout(toast.timer);
  toast.timer = setTimeout(() => { $('toast').hidden = true; }, 4500);
}

function duration(seconds) {
  seconds = Math.max(0, Math.round(seconds));
  return seconds < 60 ? `${seconds}s` : `${Math.floor(seconds / 60)}m ${String(seconds % 60).padStart(2, '0')}s`;
}
function clock(seconds) {
  const date = new Date(seconds * 1000);
  const today = date.toDateString() === new Date().toDateString();
  return date.toLocaleString([], today ? { hour: '2-digit', minute: '2-digit' } : { day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit' });
}
const machineOf = action => action in ACTIONS ? action.split('-')[0] : null;
const jobTitle = job => job.action in ACTIONS ? `${PCS[machineOf(job.action)]}: ${ACTIONS[job.action].go}` : job.action;
const lastEvent = job => job.events.at(-1)?.message || '';

// ---------- one PC panel ----------
function describe(view, job) {
  if (job) return [ACTIONS[job.action].doing, ''];
  if (running(view.state)) return [`Running ${OS[view.state]}`, ''];
  if (view.state === 'OFF') return ['Off', ''];
  if (view.state === 'TRANSITIONING') return ['Busy', 'An operation was started from the command line.'];
  if (!view.checked_at) return ['Checking', ''];
  return ['Not answering', view.detail || 'It may be starting up, or SSH is not reachable. The connection check below tells more.'];
}

function meter(label, used, total, unit) {
  const row = el('div');
  if (total === undefined) {
    row.append(el('dt', {}, label), el('dd', {}, `${number.format(used)}%`));
  } else {
    row.append(el('dt', {}, label), el('dd', {}, gib(used), el('small', {}, ` of ${gib(total)} ${unit}`)));
  }
  const bar = el('i');
  bar.style.setProperty('--fill', `${Math.max(0, Math.min(100, total === undefined ? used : used / total * 100))}%`);
  row.append(bar);
  return row;
}

function renderMeters(list, view) {
  const m = view.metrics;
  list.hidden = !running(view.state);
  if (list.hidden) return;
  const rows = [];
  if (isNumber(m.cpu_percent)) rows.push(meter('Processor', m.cpu_percent));
  if (isNumber(m.ram_used) && m.ram_total > 0) rows.push(meter('Memory', m.ram_used, m.ram_total, 'GB'));
  if (isNumber(m.gpu_percent)) rows.push(meter('Graphics', m.gpu_percent));
  if (isNumber(m.vram_used) && m.vram_total > 0) rows.push(meter('Video memory', m.vram_used, m.vram_total, 'GB'));
  if (isNumber(m.disk_used) && m.disk_total > 0) rows.push(meter(`Disk ${m.disk_mount || ''}`.trim(), m.disk_used, m.disk_total, 'GB'));
  if (!rows.length) rows.push(el('p', { className: 'none' }, m.error ? 'Usage figures are not available right now.' : 'Reading usage…'));
  list.replaceChildren(...rows);
}

function renderPc(name) {
  const view = snapshot.machines[name];
  const panel = document.querySelector(`.pc[data-machine="${name}"]`);
  const job = snapshot.jobs.find(j => j.id === view.job);
  const [headline, hint] = describe(view, job);
  panel.dataset.now = view.state;
  panel.querySelector('.state').replaceChildren(headline, ...(hint ? [el('small', {}, hint)] : []));

  const group = panel.querySelector('.switch');
  const buttons = [...group.querySelectorAll('button')];
  const position = buttons.findIndex(button => button.dataset.state === view.state);
  if (position < 0) delete group.dataset.pos; else group.dataset.pos = position;
  for (const button of buttons) {
    const current = button.dataset.state === view.state;
    button.setAttribute('aria-pressed', current);
    button.classList.toggle('going', !!job && ACTIONS[job.action].target === button.dataset.state);
    // "Off" needs a verified running OS to ask; anything else may be tried from any state.
    button.disabled = !!job || current || document.body.classList.contains('lost') ||
      (button.dataset.verb === 'off' && !running(view.state));
  }
  // Restart is offered only for an OS that is verified to be running.
  const restart = panel.querySelector('.restart');
  restart.hidden = !!job || !running(view.state);
  restart.disabled = document.body.classList.contains('lost');

  // The line under the switch: live progress, or why the last attempt failed.
  const latest = snapshot.jobs.find(j => machineOf(j.action) === name);
  const progress = panel.querySelector('.progress');
  const failed = !job && latest && latest.status !== 'success' && !running(view.state) && view.state !== 'OFF';
  progress.hidden = !job && !failed;
  progress.classList.toggle('failed', !!failed);
  if (job) progress.replaceChildren(el('span', {}, lastEvent(job) || 'Sending the request…'), el('time', {}, duration(Date.now() / 1000 - job.started)));
  else if (failed) progress.replaceChildren(el('span', {}, latest.status === 'interrupted' ? 'The dashboard restarted during the last operation, so its result is unknown.' : lastEvent(latest) || 'The last operation failed.'));
  renderMeters(panel.querySelector('.meters'), view);

  const tag = document.querySelector(`.tag[data-tag="${name}"]`);
  tag.dataset.now = view.state;
  tag.lastElementChild.textContent = job ? ACTIONS[job.action].doing : running(view.state) ? OS[view.state] : headline;
}

// ---------- ThinkPad, activity, connection check ----------
function renderThinkpad() {
  const t = snapshot.thinkpad;
  const facts = [];
  const fact = (label, value) => facts.push(el('div', {}, el('dt', {}, label), el('dd', {}, value)));
  if (isNumber(t.cpu_percent)) fact('Processor', `${number.format(t.cpu_percent)}%`);
  if (isNumber(t.ram_used) && t.ram_total > 0) fact('Memory', `${gib(t.ram_used)} of ${gib(t.ram_total)} GB`);
  if (isNumber(t.disk_used) && t.disk_total > 0) fact('Disk', `${gib(t.disk_used)} of ${gib(t.disk_total)} GB`);
  if (isNumber(t.temperature)) fact('Temperature', `${Math.round(t.temperature)} °C`);
  if (isNumber(t.battery_percent)) fact('Battery', `${Math.round(t.battery_percent)}%${t.ac_online ? ', plugged in' : t.ac_online === false ? ', on battery' : ''}`);
  if (isNumber(t.uptime)) fact('Up for', t.uptime >= 86400 ? `${Math.floor(t.uptime / 86400)} days` : `${Math.floor(t.uptime / 3600)} hours`);
  $('thinkpad-facts').replaceChildren(...facts);
}

function renderJobs() {
  const signature = snapshot.jobs.map(job => `${job.id}${job.status}${job.events.length}`).join();
  if (signature === jobsShown) return;  // Keep opened logs open between polls.
  jobsShown = signature;
  const results = { success: 'Done', failed: 'Failed', running: 'In progress', interrupted: 'Interrupted by a dashboard restart' };
  const rows = snapshot.jobs.map(job => {
    const took = job.finished ? ` in ${duration(job.finished - job.started)}` : '';
    const log = el('details', {}, el('summary', {}, 'Log'), el('pre', {}, job.events.map(e => `${new Date(e.time * 1000).toLocaleTimeString([], { hour12: false })}  ${e.message}`).join('\n') || 'No output.'));
    return el('li', { className: job.status }, el('b', {}, jobTitle(job)), el('time', {}, clock(job.started)),
      el('span', { className: 'result' }, results[job.status] + (job.status === 'success' ? took : '')), log);
  });
  $('jobs').replaceChildren(...(rows.length ? rows : [el('li', { className: 'empty' }, 'Nothing yet. Every start, switch, restart and shutdown is listed here with its log.')]));
}

function renderCheck() {
  const busy = snapshot.diagnostic_running;
  $('diagnose').disabled = busy || Object.values(snapshot.machines).some(view => view.job);
  $('diagnose').textContent = busy ? 'Checking…' : 'Run the check';
  $('diagnostic').hidden = !snapshot.diagnostic.output;
  $('diagnostic').textContent = snapshot.diagnostic.output;
}

function render() {
  $('demo').hidden = !snapshot.demo;
  for (const name of Object.keys(PCS)) renderPc(name);
  renderThinkpad();
  renderJobs();
  renderCheck();
  scene?.update(Object.fromEntries(Object.entries(snapshot.machines).map(([name, view]) => [name, view.state])));
}

// ---------- polling ----------
function setLink(live) {
  document.body.classList.toggle('lost', !live);
  $('link').className = `link ${live ? 'live' : 'lost'}`;
  $('link').textContent = live ? 'Live' : 'Reconnecting';
}

async function poll() {
  clearTimeout(timer);
  if (!csrf || document.hidden || polling) return;
  polling = true;
  try {
    snapshot = await api('/api/snapshot');
    setLink(true);
    render();
  } catch {
    if (csrf) setLink(false);
    if (snapshot) render();
  } finally {
    polling = false;
    const busy = snapshot && (snapshot.diagnostic_running || Object.values(snapshot.machines).some(view => view.job));
    if (csrf && !document.hidden) timer = setTimeout(poll, busy ? 1500 : 5000);
  }
}

// ---------- actions ----------
function ask(name, verb) {
  const action = `${name}-${verb}`, view = snapshot.machines[name], on = running(view.state);
  const pc = PCS[name], to = OS[ACTIONS[action].target];
  let title, text;
  if (verb === 'restart') {
    title = `Restart the ${pc}?`;
    text = view.state === 'UBUNTU'
      ? 'Ubuntu closes everything. The PC boots Windows first, then restarts into Ubuntu again. Unsaved work there is lost. Allow three to four minutes.'
      : `${OS[view.state]} closes everything and the PC reboots. Unsaved work there is lost. It is back in a minute or two.`;
  } else if (verb === 'off') {
    title = `Shut down the ${pc}?`;
    text = `${OS[view.state]} closes everything and powers off. Unsaved work there is lost.`;
  } else if (on) {
    title = `Restart the ${pc} into ${to}?`;
    text = `${OS[view.state]} closes everything and the PC reboots into ${to}. Unsaved work there is lost. It takes a minute or two.`;
  } else {
    title = `Start the ${pc}${name === 'main' ? ` in ${to}` : ''}?`;
    text = name === 'main' && verb === 'ubuntu'
      ? 'It wakes over the network, boots Windows first, then restarts into Ubuntu. Allow two to three minutes.'
      : 'It wakes over the network and is ready in about a minute.';
  }
  pending = { action, request_id: crypto.randomUUID(), confirmed: true };
  $('confirm-title').textContent = title;
  $('confirm-text').textContent = text;
  $('confirm-go').textContent = ACTIONS[action].go;
  $('confirm-error').textContent = '';
  $('confirm').showModal();
}

document.querySelectorAll('.switch button, .restart').forEach(button => button.addEventListener('click', () => {
  if (snapshot) ask(button.closest('.pc').dataset.machine, button.dataset.verb);
}));
$('confirm-go').addEventListener('click', async () => {
  $('confirm-go').disabled = true;
  try {
    await api('/api/actions', pending);
    $('confirm').close();
    toast(ACTIONS[pending.action].doing);
    await poll();
  } catch (error) {
    $('confirm-error').textContent = error.message;
  } finally {
    $('confirm-go').disabled = false;
  }
});
$('diagnose').addEventListener('click', async () => {
  $('diagnose').disabled = true;
  try { await api('/api/diagnose', {}); } catch (error) { toast(error.message); }
  await poll();
});

// The name tags float over the machines; picking one points at its controls.
function pick(name) {
  const target = document.querySelector(`[data-machine="${name}"]`);
  if (!target || $('app').hidden) return;
  target.scrollIntoView({ behavior: 'smooth', block: 'center' });
  target.classList.add('picked');
  setTimeout(() => target.classList.remove('picked'), 1400);
}
document.querySelectorAll('.tag').forEach(tag => tag.addEventListener('click', () => pick(tag.dataset.tag)));

// ---------- session ----------
function showLogin() {
  clearTimeout(timer);
  csrf = ''; snapshot = null; jobsShown = '';
  $('app').hidden = $('logout').hidden = true;
  $('login').hidden = false;
  $('link').className = 'link';
  $('link').textContent = 'Signed out';
  scene?.update({});
}
async function enter(token) {
  csrf = token;
  $('login').hidden = true;
  $('app').hidden = $('logout').hidden = false;
  await poll();
}
$('login').addEventListener('submit', async event => {
  event.preventDefault();
  const button = event.target.querySelector('button');
  button.disabled = true;
  $('login-error').textContent = '';
  try {
    const { csrf: token } = await api('/api/login', { password: $('password').value });
    $('password').value = '';
    await enter(token);
  } catch (error) {
    $('login-error').textContent = error.message;
  } finally {
    button.disabled = false;
  }
});
$('logout').addEventListener('click', async () => {
  try { await api('/api/logout', {}); showLogin(); } catch (error) { toast(error.message); }
});
document.addEventListener('visibilitychange', () => { if (document.hidden) clearTimeout(timer); else poll(); });

// The 3D room is optional: without WebGL the page keeps every control.
import('./scene.js')
  .then(module => { scene = module.createScene($('stage'), pick); if (snapshot) render(); })
  .catch(() => $('stage').classList.add('flat'));
api('/api/session').then(({ csrf: token }) => enter(token), showLogin);
