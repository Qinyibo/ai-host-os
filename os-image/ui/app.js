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

// 时钟：优先用服务端给的时区（/api/tasks 里的 tz），避免 VM 时区没设时显示 UTC
let serverTz = '';
function fmtClock() {
  if (serverTz) {
    try {
      return new Intl.DateTimeFormat('zh-CN', {
        timeZone: serverTz, hour: '2-digit', minute: '2-digit', hour12: false,
      }).format(new Date());
    } catch (e) { /* 时区名不合法就退回本地 */ }
  }
  const d = new Date();
  return String(d.getHours()).padStart(2, '0') + ':' + String(d.getMinutes()).padStart(2, '0');
}

// 远程控制台：屏幕上就要看到「打开什么地址 + 配对码」，用户零安装
let pairInfo = null;
async function refreshPair() {
  try {
    const p = await api('/api/pair');
    pairInfo = p;
    const txt = p.url + ' · 配对码 ' + p.code;
    const amb = $('amb-pair');
    if (amb) amb.textContent = txt;
    const bar = $('bar-pair');
    if (bar) bar.textContent = p.url;
  } catch (e) { /* 配对码不可用不影响桌面 */ }
}

async function tick() {
  try {
    const s = await api('/api/tasks');
    if (s && s.tz) serverTz = s.tz;
    renderTasks(s);
  } catch (e) { $('status').textContent = '读取失败: ' + e.message; }
  $('clock').textContent = fmtClock();
}
refreshPair();
setInterval(refreshPair, 30000);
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
  const typing = e.target && /^(input|textarea|select)$/i.test(e.target.tagName || '');
  // 单字母快捷键只在不在输入框里时生效，否则打字会把 's'/'r'/'b' 当成快捷键
  if (!typing && (e.key === 's' || e.key === 'S')) { toggleScreen(); wakeDesktop(); return; }
  if (!typing && (e.key === 'r' || e.key === 'R')) { openDocs(); wakeDesktop(); return; }
  // 开始菜单：Super / F1 开合；打开时方向键选中、回车启动、Esc 收起
  if (e.key === 'Meta' || e.key === 'OS' || e.key === 'F1') { e.preventDefault(); toggleStart(); return; }
  if (!startOpen()) {
    if (!typing && (e.key === 'b' || e.key === 'B')) { toggleBoard(); return; }
    if (e.key === 'Escape') { toggleBoard(); return; }
  } else {
    if (e.key === 'Escape') { e.preventDefault(); toggleStart(false); return; }
    if (e.key === 'ArrowDown') { e.preventDefault(); moveSel(1); return; }
    if (e.key === 'ArrowUp') { e.preventDefault(); moveSel(-1); return; }
    if (e.key === 'Enter') { e.preventDefault(); activateSel(); return; }
  }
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

// ---- 开始菜单 / 桌面图标：数据全部来自 /api/apps（真扫 .desktop）----
let appList = [];
let smSel = 0;
let smItems = [];

function startOpen() { const m = $('startmenu'); return m && !m.hidden; }

async function loadApps() {
  try { const d = await api('/api/apps'); appList = d.apps || []; } catch (e) { appList = []; }
  renderStartApps();
  renderDeskIcons();
}

const CATS = ['办公', '创作', '系统'];
// 没装应用的分组也显示出来，摆「点击安装」占位：让用户一眼看到这个系统将来有什么
const CAT_HINT = { 办公: '文档 / 表格 / 演示', 创作: '图像 / 音视频 / 开发', 系统: '终端 / 设置 / 工具' };
function renderStartApps() {
  const box = $('sm-apps');
  if (!box) return;
  box.innerHTML = '';
  for (const cat of CATS) {
    const items = appList.filter((a) => a.category === cat);
    const h = document.createElement('div');
    h.className = 'sm-cat';
    h.textContent = cat;
    box.appendChild(h);
    if (!items.length) {
      const ph = document.createElement('button');
      ph.type = 'button';
      ph.className = 'sm-app placeholder';
      ph.innerHTML = '<span class="sm-ico">＋</span><span class="sm-name">点击安装</span>' +
                     '<span class="sm-hint">' + esc(CAT_HINT[cat] || '') + '</span>';
      ph.addEventListener('click', () => {
        $('ai-state').textContent = '还没有「' + cat + '」类应用，把 .desktop 放进 /usr/share/applications 就会出现在这里';
      });
      box.appendChild(ph);
      continue;
    }
    const grid = document.createElement('div');
    grid.className = 'sm-grid';
    for (const a of items) {
      const b = document.createElement('button');
      b.type = 'button';
      b.className = 'sm-app';
      b.innerHTML = '<span class="sm-ico">' + esc((a.icon || a.name || '?').slice(0, 1)) + '</span>' +
                    '<span class="sm-name">' + esc(a.name) + '</span>';
      loadIcon(a.id, b.querySelector('.sm-ico'));
      b.addEventListener('click', () => launchApp(a.id, a.name));
      grid.appendChild(b);
      smItems.push({ el: b, action: () => launchApp(a.id, a.name) });
    }
    box.appendChild(grid);
  }
}

// 桌面 6 个图标：按名字/Exec 从同一个应用列表里挑，缺的显示「未安装」
const DESK_SLOTS = [
  { name: '文件', keys: ['文件', 'Files', 'Nautilus', 'Thunar', 'org.gnome.Nautilus'] },
  { name: '浏览器', keys: ['浏览器', 'Chromium', 'Firefox', 'Web'] },
  { name: 'ArtCraft', keys: ['ArtCraft', 'artcraft'] },
  { name: '终端', keys: ['终端', 'Terminal', 'foot', 'Konsole', 'XTerm'] },
  { name: '设置', keys: ['设置', 'Settings', '控制面板', '配置', 'configtool', 'Preferences'] },
  { name: '快照', keys: ['快照', 'Snapshot', 'Timeshift'] },
];
function findApp(keys) {
  for (const k of keys) {
    const kl = k.toLowerCase();
    const hit = appList.find((a) =>
      (a.name || '').toLowerCase().includes(kl) ||
      (a.id || '').toLowerCase().includes(kl) ||
      (a.exec || '').toLowerCase().includes(kl));
    if (hit) return hit;
  }
  return null;
}
function renderDeskIcons() {
  const box = $('deskicons');
  if (!box) return;
  box.innerHTML = '';
  for (const slot of DESK_SLOTS) {
    const app = findApp(slot.keys);
    // 未安装的不上桌面（不在桌面上放半成品）；要装什么看开始菜单的占位分组
    if (!app) continue;
    const b = document.createElement('button');
    b.type = 'button';
    b.className = 'dicon';
    const ico = document.createElement('span');
    ico.className = 'dicon-ico';
    ico.textContent = (app.icon || app.name || '?').slice(0, 1);
    const nameEl = document.createElement('span');
    nameEl.className = 'dicon-name';
    nameEl.textContent = app.name;
    b.appendChild(ico);
    b.appendChild(nameEl);
    loadIcon(app.id, ico);
    b.addEventListener('click', () => launchApp(app.id, app.name));
    b.addEventListener('dblclick', () => launchApp(app.id, app.name));
    box.appendChild(b);
  }
}

// 真实图标：/api/icon 需要 token 头，<img src> 带不了 → fetch 成 blob 再挂上去
const iconCache = new Map();
async function loadIcon(id, el) {
  if (!id) return;
  try {
    let url = iconCache.get(id);
    if (!url) {
      const r = await fetch('/api/icon?id=' + encodeURIComponent(id), {headers: authHeaders(), cache: 'force-cache'});
      if (!r.ok) return;
      url = URL.createObjectURL(await r.blob());
      iconCache.set(id, url);
    }
    const img = document.createElement('img');
    img.src = url;
    img.alt = '';
    el.textContent = '';
    el.appendChild(img);
  } catch (e) { /* 取不到就保留首字母占位 */ }
}

async function launchApp(id, name) {
  if (!id) return;
  try {
    const r = await fetch('/api/launch', {
      method: 'POST',
      headers: authHeaders({'Content-Type': 'application/json'}),
      body: JSON.stringify({id}),
    });
    const j = await r.json();
    if (!j.ok) {
      $('ai-state').textContent = '启动失败：' + (j.error || 'unknown') + (name ? '（' + name + '）' : '');
      return;
    }
    toggleStart(false);
    $('status').textContent = '已启动 ' + (j.app || name || id);
  } catch (e) {
    $('ai-state').textContent = '启动失败：' + e.message;
  }
}

function toggleStart(show) {
  const m = $('startmenu');
  if (!m) return;
  const want = (show === undefined) ? m.hidden : show;
  m.hidden = !want;
  document.body.classList.toggle('start-on', want);
  if (want) {
    $('sm-input').focus();
    if (!appList.length) loadApps();
  }
}

// 搜索：应用走 /api/search（后端扫 .desktop），文件走 /api/search 里的 workspaced 查询
let searchSeq = 0;
async function runSearch(q) {
  const box = $('sm-results');
  const seq = ++searchSeq;
  if (!q) { box.hidden = true; box.innerHTML = ''; smItems = smItems.filter((i) => i.kind !== 'search'); return; }
  let data = { apps: [], files: [] };
  try { data = await api('/api/search?q=' + encodeURIComponent(q)); } catch (e) { /* 静默：搜索不可用不挡启动 */ }
  if (seq !== searchSeq) return;
  box.innerHTML = '';
  box.hidden = false;
  smItems = [];
  const add = (title, rows, render) => {
    if (!rows.length) return;
    const h = document.createElement('div');
    h.className = 'sm-cat';
    h.textContent = title;
    box.appendChild(h);
    for (const r of rows) {
      const b = document.createElement('button');
      b.type = 'button';
      b.className = 'sm-row';
      b.innerHTML = render(r);
      b.addEventListener('click', r.__act);
      box.appendChild(b);
      smItems.push({ el: b, action: r.__act, kind: 'search' });
    }
  };
  for (const a of data.apps || []) {
    a.__act = () => launchApp(a.id, a.name);
  }
  for (const f of data.files || []) {
    f.__act = () => { $('ai-state').textContent = '文件：' + (f.path || f.name || ''); };
  }
  add('应用', data.apps || [], (a) => '<b>' + esc(a.name) + '</b><span class="sm-hint">' + esc(a.exec || '') + '</span>');
  add('文件', data.files || [], (f) => '<b>' + esc(f.name || f.path || '') + '</b><span class="sm-hint">' + esc(f.path || '') + '</span>');
  if (!smItems.length) {
    const p = document.createElement('div');
    p.className = 'sm-empty';
    p.textContent = '没有匹配项';
    box.appendChild(p);
  }
  smSel = 0;
  paintSel();
}

function paintSel() {
  smItems.forEach((it, i) => it.el.classList.toggle('sel', i === smSel));
}
function moveSel(d) {
  if (!smItems.length) return;
  smSel = (smSel + d + smItems.length) % smItems.length;
  paintSel();
}
function activateSel() {
  const it = smItems[smSel];
  if (it) it.action();
}

$('start-btn').addEventListener('click', (e) => { e.stopPropagation(); toggleStart(); });
$('sm-input').addEventListener('input', (e) => runSearch(e.target.value.trim()));
$('sm-input').addEventListener('keydown', (e) => {
  if (e.key === 'Enter') {
    e.preventDefault();
    if (smItems.length) activateSel();
    else if (appList.length) launchApp(appList[0].id, appList[0].name);
    else { $('sm-input').value = ''; runSearch(''); }
  }
});
$('ai-input').addEventListener('keydown', async (e) => {
  if (e.key !== 'Enter') return;
  e.preventDefault();
  const prompt = $('ai-input').value.trim();
  if (!prompt) return;
  $('ai-state').textContent = '提交中…';
  try {
    const r = await fetch('/api/task_new', {
      method: 'POST',
      headers: authHeaders({'Content-Type': 'application/json'}),
      body: JSON.stringify({prompt}),
    });
    const j = await r.json();
    if (!j.ok) throw new Error(j.error || 'failed');
    $('ai-input').value = '';
    $('ai-state').textContent = '已提交：' + (j.task_id || '') + ' · ' + prompt;
    tick();
  } catch (err) {
    $('ai-state').textContent = '提交失败：' + err.message;
  }
});

loadApps();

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
