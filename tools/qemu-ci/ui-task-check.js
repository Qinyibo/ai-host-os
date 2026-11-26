// ui-task-check.js —— 任务卡的真实 DOM 文本（六幕 03–06 的语义判据都用它，比像素硬）
(() => {
  const tasks = document.getElementById("tasks");
  const docs = document.getElementById("docs");
  const docsEmpty = document.getElementById("docs-empty");
  const txt = (el) => (el && el.innerText ? el.innerText.replace(/\s+/g, " ").trim() : "");
  const badges = tasks ? Array.from(tasks.querySelectorAll(".badge, .state, .chip")).map((e) => e.textContent.trim()) : [];
  const steps = tasks ? Array.from(tasks.querySelectorAll(".step")).map((e) => e.textContent.trim()) : [];
  const btnTexts = tasks ? Array.from(tasks.querySelectorAll("button")).map((e) => e.textContent.trim()) : [];
  return JSON.stringify({
    start_hidden: (document.getElementById("startmenu") || {}).hidden,
    capsule: document.body.classList.contains("capsule-mode"),
    status: (document.getElementById("status") || {}).textContent || "",
    tasks_text: txt(tasks).slice(0, 1200),
    badges: badges,
    steps: steps,
    buttons: btnTexts,
    docs_visible: docs ? !docs.hidden : null,
    docs_text: txt(docs).slice(0, 2000),
    // 诊断：空态文案到底是不是真的被隐藏（hidden 属性 + computed display 都给，
    // measure 用 innerText 时它会自动排除 display:none 的元素，两者不一致就说明有 CSS 覆盖）
    docs_empty_hidden: docsEmpty ? docsEmpty.hidden : null,
    docs_empty_display: docsEmpty ? getComputedStyle(docsEmpty).display : null,
    docs_empty_text_len: docsEmpty ? (docsEmpty.textContent || "").length : null,
  });
})()
