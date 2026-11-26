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

// ---------------------------------------------------------------- 真桌面的两层
// 背景层（壁纸 + 桌面图标）是独立进程 ai-desktop（wlr-layer-shell background），
// 这个页面只是**浮动面板**：收起 = 右下角 420×64 的「AI 胶囊」，展开 = 900×620 居中。
// 几何由后端 /api/panel 通过 sway IPC 改，页面只按自身宽度自适应（所以不用前端猜窗口尺寸）。
const LAYER = new URLSearchParams(location.search).has('layer');
const CAPSULE_BREAK = 600; // 面板宽度 < 600 视为收起态
if (LAYER) document.body.classList.add('layer');

function capsuleMode() { return window.innerWidth < CAPSULE_BREAK; }
async function panelOp(op) {
  try {
    await fetch('/api/panel', {
      method: 'POST',
      headers: authHeaders({'Content-Type': 'application/json'}),
      body: JSON.stringify({op}),
    });
  } catch (e) { /* 面板开合失败不阻塞页面 */ }
}
function applyCapsule() {
  const cap = capsuleMode();
  document.body.classList.toggle('capsule-mode', cap);
  const el = $('capsule');
  if (el) el.hidden = !cap;
  // 从胶囊展开成面板：直接给用户开始菜单（不然展开了个空桌面）
  if (!cap && document.body.dataset.wasCapsule === '1') {
    document.body.dataset.wasCapsule = '0';
    setTimeout(() => { try { toggleStart(true); } catch (e) {} }, 120);
  }
  if (cap) document.body.dataset.wasCapsule = '1';
}
function bindCapsule() {
  const el = $('capsule');
  if (!el) return;
  el.addEventListener('click', () => panelOp('expand'));
  applyCapsule();
}
window.addEventListener('resize', applyCapsule);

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
  // 失同步兜底：菜单已经被别的路径关掉、但 body 上还留着 start-on 类时清掉。
  // （2026-11-26：这个类曾经长期留存，配合 CSS 的整页降透明度，把 03/04/06 交付截图弄成半透明。）
  if (document.body.classList.contains('start-on') && !startOpen()) {
    document.body.classList.remove('start-on');
  }
  try {
    const s = await api('/api/tasks');
    if (s && s.tz) serverTz = s.tz;
    renderTasks(s);
  } catch (e) { $('status').textContent = '读取失败: ' + e.message; }
  $('clock').textContent = fmtClock();
  // 项目资料跟着数据走，不等任务 done：真实使用里结果文件可能随时落地，
  // 用户要的是「AI 到底干成了没有」随时看得见（05 幕曾经文件已 41 字节、界面还写
  // 「这个任务还没有产出文件」，这就是本项目要解决的那个问题本身）。
  try { await refreshDocs(); } catch (e) { /* 结果区刷新失败不阻塞时钟/状态 */ }
  // 胶囊态也要能一眼看出在跑什么
  const capMeta = $('capsule-meta');
  if (capMeta) {
    const st = $('status').textContent;
    capMeta.textContent = st.length > 22 ? st.slice(0, 22) + '…' : st;
  }
}
refreshPair();
setInterval(refreshPair, 30000);

// 屏幕上的「AI 接入」：MCP 地址 + token + 二维码，任何支持 MCP 的客户端填进去就能连。
// 数据来自 ai-remote 写的 /run/ai-host/mcp.json（ai-fused 只在 X-Ai-Token 下转发），
// token 只出现在本机这块屏幕上：不进 URL、不写日志、不下发到页面以外。
async function refreshMcp() {
  try {
    const m = await api('/api/mcp');
    if (!m || !m.line) return;
    const line = $('amb-mcp');
    if (line) {
      line.textContent = m.line;
      line.title = '点一下复制这行，填进支持 MCP 的客户端';
      if (!line.dataset.bound) {
        line.dataset.bound = '1';
        line.addEventListener('click', () => {
          try { navigator.clipboard.writeText(m.line); line.style.background = 'rgba(53,87,73,.12)'; setTimeout(() => { line.style.background = ''; }, 600); } catch (e) { /* 没有剪贴板权限就手动选 */ }
        });
      }
    }
    const qr = $('amb-qr');
    if (qr && m.qr_svg && m.qr_svg.trim().startsWith('<svg') && qr.dataset.done !== String(m.generated_at)) {
      qr.innerHTML = m.qr_svg;
      qr.dataset.done = String(m.generated_at);
    }
  } catch (e) { /* 还没生成 MCP 接入信息时静默 */ }
}
refreshMcp();
setInterval(refreshMcp, 60000);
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
  if (e.key === 'Meta' || e.key === 'OS' || e.key === 'F1') {
    e.preventDefault();
    if (LAYER) { panelOp('toggle'); return; }
    toggleStart();
    return;
  }
  if (!startOpen()) {
    if (!typing && (e.key === 'b' || e.key === 'B')) { toggleBoard(); return; }
    // layer 模式下 Esc = 面板收起成胶囊（sway 快捷键抢不到时这里是兜底）
    if (e.key === 'Escape') { if (LAYER && !capsuleMode()) { panelOp('collapse'); return; } toggleBoard(); return; }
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

// 一次点击就能打字：面板是 sway 管理的普通窗口，第一次点它时 Wayland 只把窗口激活，
// 焦点不落到控件上，用户会觉得「要再点一次」。这里在 pointerdown 捕获阶段补一次 focus()，
// 让「点一下 → 立刻输入」成立；只对 input/textarea 生效，点按钮/磁贴不受影响。
document.addEventListener('pointerdown', (e) => {
  const t = e.target;
  const inp = t && t.closest ? t.closest('input, textarea') : null;
  if (!inp || document.activeElement === inp) return;
  setTimeout(() => {
    try {
      if (document.activeElement !== inp) inp.focus();
      const n = (inp.value || '').length;
      try { inp.setSelectionRange(n, n); } catch (_) { /* number 类输入框不支持 */ }
    } catch (_) { /* 聚焦失败不阻塞点击本身 */ }
  }, 0);
}, true);
bindCapsule();
wakeDesktop();
tick();
setInterval(tick, 3000);

// ---- 项目资料：真读 /api/results（后端直接读 /var/lib/ai-host/work/<task>/results）----
// tick 每 3 秒调 refreshDocs：结果区永远反映「磁盘上现在有什么」，而不是「上次打开时有什么」。
// docsSeq 是「最后一次渲染才写 DOM」的序号：tick 的定时刷新和点「项目资料」可能并发，
// 不加这个会出现「空态文案 + 文件列表同时显示」的半新半旧状态（05 幕实测遇到过）。
let docsBusy = false;
let docsSeq = 0;
async function refreshDocs() {
  if (docsBusy) return; // 上一轮还没回来就不叠加请求
  docsBusy = true;
  try { await renderDocs(); } finally { docsBusy = false; }
}
async function renderDocs() {
  const my = ++docsSeq;
  let data = { files: [], task_id: '', error: '' };
  try { data = await api('/api/results'); } catch (e) { data.error = e.message; }
  if (my !== docsSeq) return; // 有更晚的一次渲染在跑，让它写
  $('docs-task').textContent = (data.task_id ? '· ' + data.task_id : '');
  const ul = $('docs-files');
  ul.innerHTML = '';
  const files = data.files || [];
  // 空态文案与文件列表**互斥**，双保险：既设 hidden，也把文案清空。
  // 只靠 hidden 不够——05 幕实测出现过「result.txt 已显示 + 还说『这个任务还没有产出文件』」
  // 同屏并存；用户要的是「AI 到底干成了没有」一眼看清，两句话打架就是这个项目要解决的问题本身。
  const emptyEl = $('docs-empty');
  if (files.length > 0) {
    emptyEl.hidden = true;
    emptyEl.textContent = '';
  } else {
    emptyEl.hidden = false;
    emptyEl.textContent = data.error ? ('读取失败: ' + data.error) : '这个任务还没有产出文件';
  }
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
// ArtCraft Launcher 的 .desktop id（办公组三个占位都绑到它，按需下载 WordCraft/GridCraft/DeckCraft）
const ART_LAUNCHER_ID = 'ai.storyteller.artcraft-launcher.desktop';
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
      // 「办公」不预装套件（LibreOffice 约 400MB，4GB 机吃不消）：
      // 三个占位直接绑到 ArtCraft Launcher，点了就打开 launcher，由它按需下载 WordCraft/GridCraft/DeckCraft。
      const OFFICE = [
        { name: '文档', hint: 'WordCraft' },
        { name: '表格', hint: 'GridCraft' },
        { name: '演示', hint: 'DeckCraft' },
      ];
      const grid = document.createElement('div');
      grid.className = 'sm-grid';
      for (const o of OFFICE) {
        const b = document.createElement('button');
        b.type = 'button';
        b.className = 'sm-app placeholder';
        b.innerHTML = '<span class="sm-ico">' + esc(o.name.slice(0, 1)) + '</span>' +
                      '<span class="sm-name">' + esc(o.name) + '</span>' +
                      '<span class="sm-hint">点击安装 · 由 ArtCraft Launcher 提供</span>';
        const act = () => {
          $('ai-state').textContent = o.name + '：已打开 ArtCraft Launcher，在里面选 ' + o.hint + ' 安装';
          launchApp(ART_LAUNCHER_ID, 'ArtCraft Launcher');
        };
        b.addEventListener('click', act);
        grid.appendChild(b);
        smItems.push({ el: b, action: act });
      }
      box.appendChild(grid);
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
  updateMenuMore();
}

// 「还有 N 个 · 滚动查看」：菜单放不下时，滚动区边界会切到半行图标，
// 与其让用户以为丢了东西，不如直接把剩余数量写在下面（这条判据在 demo 里也会断言）。
function updateMenuMore() {
  const box = $('sm-apps');
  const more = $('sm-more');
  if (!box || !more) return;
  // 等一次布局再做测量（renderStartApps/toggleStart 刚改完 DOM）；
  // 用定时器而不是 requestAnimationFrame：菜单从 hidden 变显示时 rAF 有时还在旧布局上取高度
  setTimeout(() => {
    // 菜单还 hidden 时所有 offsetHeight 都是 0，量不了（首次 loadApps 就发生在 hidden 状态）
    if (!box.clientHeight) return;
    // ① 先让 CSS 决定自然高度，再把滚动区收口到「整行边界」：底边不许切在图标中间
    //    （2026-11-26：02 幕里「系统」那一行被裁在一半，看起来像 bug）
    box.style.height = '';
    box.style.flex = '';
    const avail = box.clientHeight;
    const top = box.offsetTop;
    let boundary = 0;
    for (const el of box.querySelectorAll('.sm-grid, .sm-app, .sm-empty')) {
      const bottom = (el.offsetTop - top) + el.offsetHeight;
      if (bottom <= avail + 1 && bottom > boundary) boundary = bottom;
    }
    if (boundary > 0 && boundary + 2 < box.scrollHeight) {
      box.style.height = Math.ceil(boundary) + 'px';
      box.style.flex = '0 0 auto';
    }
    // ② 用收口后的可视高度数「还有几个」
    const bottom = box.clientHeight;
    const tiles = Array.from(box.querySelectorAll('.sm-app'));
    const hidden = tiles.filter((t) => (t.offsetTop + t.offsetHeight - box.offsetTop) > bottom + 1).length;
    if (hidden > 0) {
      more.hidden = false;
      more.textContent = '还有 ' + hidden + ' 个 · 滚动查看 ↓';
    } else {
      more.hidden = true;
      more.textContent = '';
    }
  }, 60);
}
$('sm-apps') && $('sm-apps').addEventListener('scroll', updateMenuMore);

// ---- 页面内拼音兜底（Q3b）：系统输入法在这两个框里用不了，就自己给一层 ----
// 边界：只作用于 #sm-input（搜索）和 #ai-input（跟 AI 说），不碰第三方应用。
// 数据按需加载：第一次在这两个框里打字母时才去取 pinyin-table.js（14KB）。
// 实测背景：Chromium 131（Playwright 构建）即使带 --enable-wayland-ime、输入框真聚焦，
// WAYLAND_DEBUG 里也没有一次 zwp_text_input_manager_v3.get_text_input —— 系统 IME 这条路走不通。
let pyTable = null;
let pyLoading = null;
let imeState = null;
function loadPinyin() {
  if (pyTable) return Promise.resolve(pyTable);
  if (pyLoading) return pyLoading;
  pyLoading = new Promise((resolve) => {
    const s = document.createElement('script');
    s.src = '/pinyin-table.js';
    s.onload = () => { pyTable = window.AI_PINYIN_TABLE || {}; resolve(pyTable); };
    s.onerror = () => { pyTable = {}; resolve(pyTable); };
    document.head.appendChild(s);
  });
  return pyLoading;
}
function imeHide() {
  const b = $('ime-bar');
  if (b) { b.hidden = true; b.innerHTML = ''; }
  imeState = null;
}
function imeTrailing(el) {
  const v = el.value || '';
  const end = (el.selectionEnd === null || el.selectionEnd === undefined) ? v.length : el.selectionEnd;
  const m = v.slice(0, end).match(/[a-z]+$/);
  return m ? { syl: m[0], end } : { syl: '', end };
}
async function imeUpdate(el) {
  const { syl } = imeTrailing(el);
  if (!syl) return imeHide();
  const t = await loadPinyin();
  // 最长后缀匹配：用户可能是「ni」也可能一口气打「nihao」
  for (let n = syl.length; n >= 1; n--) {
    const key = syl.slice(-n);
    const chars = t[key];
    if (chars) return imeShow(el, key, chars.slice(0, 9));
  }
  imeHide();
}
function imeShow(el, key, chars) {
  const bar = $('ime-bar');
  if (!bar || !chars) return imeHide();
  const r = el.getBoundingClientRect();
  bar.style.left = Math.round(r.left) + 'px';
  bar.style.top = Math.round(r.bottom + 6) + 'px';
  bar.hidden = false;
  bar.innerHTML = '';
  imeState = { el: el, key: key, chars: chars };
  for (let i = 0; i < chars.length; i++) {
    const ch = chars[i];
    const b = document.createElement('button');
    b.type = 'button';
    b.className = 'ime-cand';
    b.innerHTML = '<b>' + (i + 1) + '</b>' + esc(ch);
    b.addEventListener('mousedown', (ev) => { ev.preventDefault(); imeCommit(el, key, ch); });
    bar.appendChild(b);
  }
}
function imeCommit(el, key, ch) {
  const v = el.value || '';
  const end = (el.selectionEnd === null || el.selectionEnd === undefined) ? v.length : el.selectionEnd;
  const before = v.slice(0, end);
  const idx = before.lastIndexOf(key);
  if (idx < 0) return imeHide();
  const nv = before.slice(0, idx) + ch + v.slice(end);
  el.value = nv;
  const pos = idx + ch.length;
  try { el.setSelectionRange(pos, pos); } catch (e) {}
  imeHide();
  el.dispatchEvent(new Event('input', { bubbles: true }));
}
function imeKey(e) {
  const bar = $('ime-bar');
  if (!bar || bar.hidden || !imeState) return;
  if (/^[1-9]$/.test(e.key)) {
    const ch = imeState.chars[Number(e.key) - 1];
    if (ch) { e.preventDefault(); imeCommit(imeState.el, imeState.key, ch); }
    return;
  }
  if (e.key === ' ' || e.key === 'Enter') {
    e.preventDefault();
    imeCommit(imeState.el, imeState.key, imeState.chars[0]);
    return;
  }
  if (e.key === 'Escape') { e.preventDefault(); imeHide(); }
}
function bindImeFallback() {
  ['sm-input', 'ai-input'].forEach((id) => {
    const el = $(id);
    if (!el) return;
    el.addEventListener('input', () => { imeUpdate(el).catch(() => {}); });
    el.addEventListener('keydown', imeKey);
    el.addEventListener('blur', () => setTimeout(imeHide, 150));
  });
}
bindImeFallback();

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
  // layer 模式下桌面图标由 ai-desktop（background 层）画，页面不再画第二份
  if (LAYER) { box.innerHTML = ''; return; }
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
    // 菜单刚显示时才有真实布局：滚动提示必须在这时候重算
    // （首次 loadApps 发生在菜单还是 hidden 的时候，那时所有 offsetHeight 都是 0）
    updateMenuMore();
  }
}
window.addEventListener('resize', updateMenuMore);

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
