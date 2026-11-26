'use strict';
// token 只在首屏由 ai-fused 注入到页面里（不进 URL、不进历史/referrer）；
// 立刻搬到 sessionStorage 并从全局抹掉，之后所有请求走 X-Ai-Token 头。
const token = (() => {
  const injected = window.__AI_TOKEN__ || '';
  try { delete window.__AI_TOKEN__; } catch (_) { window.__AI_TOKEN__ = undefined; }
  if (injected) { try { sessionStorage.setItem('ai.token', injected); } catch (_) {} return injected; }
  try { return sessionStorage.getItem('ai.token') || ''; } catch (_) { return ''; }
})();
const authHeaders = (extra) => Object.assign({'X-Ai-Token': token}, extra || {});
const $ = (id) => document.getElementById(id);
const esc = (v) => String(v).replace(/[&<>"']/g, (c) => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));

async function api(path) {
  const r = await fetch(path, {cache: 'no-store', headers: authHeaders()});
  if (!r.ok) throw new Error('HTTP ' + r.status);
  return r.json();
}

const STEP_DEFS = ['批准', 'AI 执行', '等你确认', '完成'];
// 步骤条的当前位置完全由真实状态推出：waiting 带 handoff（tab_origin）才是「等你确认」，
// 不带 handoff 的 waiting 是「等你批准」。
function stepIndex(state, hasHandoff) {
  if (state === 'done') return 3;
  if (state === 'cancelled') return -1;
  if (state === 'manual') return 2;
  if (state === 'running' || state === 'paused') return 1;
  if (state === 'waiting') return hasHandoff ? 2 : 0;
  return 1;
}
function stepList(state, hasHandoff) {
  const cur = stepIndex(state, hasHandoff);
  return '<div class="steps">' + STEP_DEFS.map((name, i) => {
    const cls = i < cur ? 'done' : (i === cur ? 'now' : 'todo');
    return '<span class="step ' + cls + '">' + name + '</span>';
  }).join('') + '</div>';
}

function renderTasks(summary) {  const list = $('tasks');
  const states = summary.states || {};
  const running = states.running || 0;
  // manual 也是「等人」：状态栏和看板都要算进待接管，否则 manual 时显示「0 项运行中 · 0 待接管」
  const waiting = (states.waiting || 0) + (states.manual || 0);
  $('status').textContent = running + ' 项运行中' + (waiting ? ' · ' + waiting + ' 项待接管' : '');
  $('amb-running').textContent = running;
  $('amb-waiting').textContent = '待接管 ' + waiting;

  const tasks = summary.tasks || [];
  list.innerHTML = '';
  $('empty').hidden = tasks.length > 0;
  for (const t of tasks.slice(0, 50)) {
    const li = document.createElement('li');
    li.className = 'task';
    const scopes = Array.isArray(t.scopes) ? t.scopes : [];
    li.innerHTML =
      '<span class="badge ' + esc(t.state) + '">' + esc(t.state) + '</span>' +
      '<span class="label">' + esc(t.label) + '</span>' +
      '<span class="meta">' + esc(t.step || '') + ' · ' + esc(t.elapsed_sec || 0) + 's</span>' +
      stepList(t.state, !!t.tab_origin) +
      '<div class="kv"><span>允许读取</span><b>' +
        (scopes.length ? scopes.map(esc).join(' · ') : '—') + '</b></div>' +
      '<div class="kv"><span>保存位置</span><b>' + esc(t.results_dir || '—') + '</b></div>' +
      (t.prompt ? '<div class="kv"><span>任务说明</span><b>' + esc(t.prompt) + '</b></div>' : '');
    if (t.state === 'manual' || t.state === 'waiting') {
      li.classList.add('manual-locked');
      const manual = t.state === 'manual';
      const card = document.createElement('div');
      card.className = 'handoff-card';
      card.innerHTML =
        '<div class="ho-title">浏览器 · ' + (manual ? '你在操作' : '等你接管') + '</div>' +
        '<div class="ho-origin">' + esc(t.tab_origin || '(未知域名)') + '</div>' +
        (manual ? '' : '<div class="ho-hint">AI 停在需要人确认的页面，处理完点这里继续</div>') +
        '<button class="ho-btn" type="button">' + (manual ? '交还 AI 继续' : '我来接管') + '</button>';
      card.querySelector('button').addEventListener('click', async () => {
        const btn = card.querySelector('button');
        btn.disabled = true;
        try {
          const r = await fetch('/api/handback', {
            method: 'POST', headers: authHeaders({'Content-Type': 'application/json'}),
            body: JSON.stringify({task_id: t.id}),
          });
          const j = await r.json();
          if (!j.ok) throw new Error(j.error || 'handback failed');
          btn.textContent = '已交还（' + j.state + '）';
          tick();
        } catch (e) {
          btn.disabled = false;
          btn.textContent = '失败：' + e.message;
        }
      });
      li.appendChild(card);
    }
    // 动作按钮：按真实状态给可用动作，全部走真接口（handback / ctl），点错会有错误回显
    const actions = [];
    if (t.state === 'running') actions.push(['暂停', 'ctl', 'pause']);
    if (t.state === 'paused') actions.push(['继续执行', 'ctl', 'resume']);
    if (t.state === 'waiting' || t.state === 'manual') actions.push(['交还 AI 继续', 'handback', '']);
    if (t.state === 'manual' || t.state === 'paused') actions.push(['完成', 'ctl', 'complete']);
    if (t.state === 'done' || t.state === 'cancelled') actions.push(['查看结果', 'docs', '']);
    if (actions.length) {
      const row = document.createElement('div');
      row.className = 'action-row';
      for (const [label, kind, op] of actions) {
        const b = document.createElement('button');
        b.type = 'button';
        b.className = kind === 'docs' ? 'act' : 'act primary';
        b.textContent = label;
        b.addEventListener('click', async () => {
          b.disabled = true;
          try {
            if (kind === 'docs') { await openDocs(true); b.disabled = false; return; }
            const url = kind === 'handback' ? '/api/handback' : '/api/ctl';
            const body = kind === 'handback' ? {task_id: t.id} : {task_id: t.id, op};
            const r = await fetch(url, {
              method: 'POST', headers: authHeaders({'Content-Type': 'application/json'}),
              body: JSON.stringify(body),
            });
            const j = await r.json();
            if (!j.ok) throw new Error(j.error || (kind === 'handback' ? 'handback failed' : 'ctl failed'));
            b.textContent = label + ' ✓';
            tick();
          } catch (e) {
            b.disabled = false;
            b.textContent = '失败：' + e.message;
          }
        });
        row.appendChild(b);
      }
      li.appendChild(row);
    }
    list.appendChild(li);
  }
}

async function tick() {
  try { renderTasks(await api('/api/tasks')); } catch (e) { $('status').textContent = '读取失败: ' + e.message; }
  const d = new Date();
  $('clock').textContent = String(d.getHours()).padStart(2, '0') + ':' + String(d.getMinutes()).padStart(2, '0');
}
// 默认是桌面（系统栏 + 任务面板）；待机看板只在「空闲 60s」或用户按 Esc 时出现，
// 任何键鼠交互立刻回桌面。
const FORCE_DESKTOP = new URLSearchParams(location.search).has("desktop");
const IDLE_MS = 180000; // 默认桌面；空闲 3 分钟且无任务时才切待机看板（demo 首屏必须是桌面）
let idleTimer = null;
function showAmbient(show) {
  const amb = $('ambient');
  if (amb) amb.hidden = !show;
  // 看板是「另一层」而不是桌面上的叠字：进看板时把任务面板/启动面板/快捷方式/系统栏一起藏掉，
  // 但保留 body 的壁纸渐变（主色占比仍远低于 95% 硬线）。
  document.body.classList.toggle('board-on', !!show);
}
function armIdle() {
  if (FORCE_DESKTOP) return; // 演示/回归：强制停在桌面视图
  clearTimeout(idleTimer);
  idleTimer = setTimeout(() => {
    const running = Number($('amb-running')?.textContent || 0);
    if (running === 0) showAmbient(true); // 有任务在跑时不进看板
  }, IDLE_MS);
}
function wakeDesktop() {
  showAmbient(false);
  armIdle();
}
function toggleBoard() {
  const amb = $('ambient');
  if (!amb) return;
  const show = amb.hidden;
  showAmbient(show);
  if (!show) armIdle();
}
document.addEventListener('keydown', (e) => {
  if (e.key === 's' || e.key === 'S') { toggleScreen(); wakeDesktop(); return; }
  if (e.key === 'r' || e.key === 'R') { openDocs(); wakeDesktop(); return; }
  // 'b' 与 Esc 都能切待机看板；Chromium 的 --app 窗口会吞掉 Escape（全屏退出语义），
  // demo/键盘用户用 'b' 更可靠。
  if (e.key === 'b' || e.key === 'B') { toggleBoard(); return; }
  if (e.key === 'Escape') { toggleBoard(); return; }
  wakeDesktop();
});
document.addEventListener('mousemove', wakeDesktop);
document.addEventListener('click', wakeDesktop);
wakeDesktop();
tick();
setInterval(tick, 3000);

// ---- 项目资料：真读 /api/results（后端直接读 /var/lib/ai-host/work/<task>/results）----
async function renderDocs() {
  let data = { files: [], task_id: '', error: '' };
  try { data = await api('/api/results'); } catch (e) { data.error = e.message; }
  $('docs-task').textContent = (data.task_id ? '· ' + data.task_id : '');
  const ul = $('docs-files');
  ul.innerHTML = '';
  const files = data.files || [];
  $('docs-empty').hidden = files.length > 0;
  if (data.error) { $('docs-empty').hidden = false; $('docs-empty').textContent = '读取失败: ' + data.error; }
  for (const f of files) {
    const li = document.createElement('li');
    li.className = 'doc';
    const head = document.createElement('div');
    head.className = 'doc-head';
    head.textContent = f.name + ' · ' + f.size + ' 字节';
    li.appendChild(head);
    if (typeof f.content === 'string' && f.content) {
      const pre = document.createElement('pre');
      pre.className = 'doc-body';
      pre.textContent = f.content;
      li.appendChild(pre);
    }
    ul.appendChild(li);
  }
}
async function openDocs(show) {
  const docs = $('docs');
  const want = (show === undefined) ? docs.hidden : show;
  docs.hidden = !want;
  if (want) await renderDocs();
}
$('open-docs').addEventListener('click', (e) => { e.stopPropagation(); openDocs(); });

// ---- 业务空间画面：canvas 帧流（业务 Chromium 永不出现在屏幕上）----
const br = window.__BR__ || { port: '', token: '' };
let screenSpace = null;
let screenStop = null;

function stopFrames() {
  if (screenStop) { screenStop(); screenStop = null; }
}

async function toggleScreen() {
  const canvas = $('screen');
  if (!canvas) return;
  if (!canvas.hidden) { canvas.hidden = true; stopFrames(); return; }
  let data = { spaces: [] };
  try { data = await api('/api/spaces'); } catch (e) { /* 空间不可用时只显示任务视图 */ }
  const list = data.spaces || [];
  const sp = list.find((s) => s.state !== 'evicted') || list[0];
  if (!sp) { $('status').textContent = '没有可显示的空间'; return; }
  screenSpace = sp;
  canvas.hidden = false;
  startFrames(canvas);
}

function startFrames(canvas) {
  stopFrames();
  const ctx = canvas.getContext('2d');
  let stopped = false;
  const url = 'http://127.0.0.1:' + br.port + '/frame?space=' + encodeURIComponent(screenSpace.space_id);
  const tick = async () => {
    if (stopped) return;
    try {
      const r = await fetch(url, { headers: { 'X-Br-Token': br.token }, cache: 'no-store' });
      if (r.ok) {
        const bmp = await createImageBitmap(await r.blob());
        if (canvas.width !== bmp.width) canvas.width = bmp.width;
        if (canvas.height !== bmp.height) canvas.height = bmp.height;
        ctx.drawImage(bmp, 0, 0);
        bmp.close && bmp.close();
      }
    } catch (e) { /* 空间被驱逐/未就绪时静默重试 */ }
    setTimeout(tick, 250); // ~4fps
  };
  tick();
  screenStop = () => { stopped = true; };

  canvas.onclick = async (ev) => {
    if (!screenSpace) return;
    const rect = canvas.getBoundingClientRect();
    const x = Math.round((ev.clientX - rect.left) * canvas.width / rect.width);
    const y = Math.round((ev.clientY - rect.top) * canvas.height / rect.height);
    try {
      await fetch('http://127.0.0.1:' + br.port + '/input?space=' + encodeURIComponent(screenSpace.space_id), {
        method: 'POST',
        headers: { 'X-Br-Token': br.token, 'Content-Type': 'application/json' },
        body: JSON.stringify({ type: 'click', x, y }),
      });
    } catch (e) { /* ignore */ }
  };
}
