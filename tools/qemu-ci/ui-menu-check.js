// ui-menu-check.js —— 面板展开后：开始菜单是否真的打开了（CDP 读真实 DOM）
(() => {
  const m = document.getElementById("startmenu");
  const ai = document.getElementById("ai-input");
  const apps = document.getElementById("sm-apps");
  return JSON.stringify({
    start_hidden: m ? m.hidden : null,
    has_ai_input: !!ai,
    app_tiles: apps ? apps.querySelectorAll(".sm-app").length : 0,
    capsule: document.body.classList.contains("capsule-mode"),
    width: window.innerWidth,
    height: window.innerHeight,
  });
})()
