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
    if (t.state === 'manual') {
      li.classList.add('manual-locked');
      const card = document.createElement('div');
      card.className = 'handoff-card';
      card.innerHTML =
        '<div class="ho-title">浏览器 · 你在操作</div>' +
        '<div class="ho-origin">' + esc(t.tab_origin || '(未知域名)') + '</div>' +
        '<button class="ho-btn" type="button">交还 AI 继续</button>';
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
