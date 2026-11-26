// ui-open-menu.js —— 显式打开开始菜单（点 dock 上的「开始」）
//
// 为什么不让它靠窗口宽度变化自动打开：`applyCapsule()` 在展开时用 120ms 定时器兜底开菜单，
// 那是给人手点的体验优化；demo 要的是**确定性**——第 2 幕曾经偶发 start_hidden=true。
// 这里直接点按钮，再回读 #startmenu.hidden 作为证据。
(() => {
  const m = document.getElementById('startmenu');
  if (!m) return JSON.stringify({ ok: false, why: 'no startmenu' });
  if (!m.hidden) return JSON.stringify({ ok: true, already: true, hidden: false });
  const b = document.getElementById('start-btn');
  if (!b) return JSON.stringify({ ok: false, why: 'no start-btn' });
  b.click();
  return JSON.stringify({ ok: true, already: false, hidden: m.hidden });
})()
