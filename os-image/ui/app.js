'use strict';
const token = new URLSearchParams(location.search).get('token') || '';
const $ = (id) => document.getElementById(id);
const esc = (v) => String(v).replace(/[&<>"']/g, (c) => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));

async function api(path) {
  const r = await fetch(path + '?token=' + encodeURIComponent(token), {cache: 'no-store'});
  if (!r.ok) throw new Error('HTTP ' + r.status);
  return r.json();
}

function renderTasks(summary) {
  const list = $('tasks');
  const states = summary.states || {};
  const running = states.running || 0;
  const waiting = states.waiting || 0;
  $('status').textContent = running + ' 项运行中' + (waiting ? ' · ' + waiting + ' 项待接管' : '');
  $('amb-running').textContent = running;
  $('amb-waiting').textContent = '待接管 ' + waiting;

  const tasks = summary.tasks || [];
  list.innerHTML = '';
  $('empty').hidden = tasks.length > 0;
  for (const t of tasks.slice(0, 50)) {
    const li = document.createElement('li');
    li.className = 'task';
    li.innerHTML =
      '<span class="badge ' + esc(t.state) + '">' + esc(t.state) + '</span>' +
      '<span class="label">' + esc(t.label) + '</span>' +
      '<span class="meta">' + esc(t.step || '') + ' · ' + esc(t.elapsed_sec || 0) + 's</span>';
    list.appendChild(li);
  }
}

async function tick() {
  try { renderTasks(await api('/api/tasks')); } catch (e) { $('status').textContent = '读取失败: ' + e.message; }
  const d = new Date();
  $('clock').textContent = String(d.getHours()).padStart(2, '0') + ':' + String(d.getMinutes()).padStart(2, '0');
}
document.addEventListener('keydown', (e) => {
  if (e.key === 'Escape') {
    const amb = $('ambient');
    amb.hidden = !amb.hidden;
  }
});
tick();
setInterval(tick, 3000);
