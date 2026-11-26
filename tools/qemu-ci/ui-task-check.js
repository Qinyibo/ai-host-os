// ui-task-check.js —— 任务卡的真实 DOM 文本（六幕 03–06 的语义判据都用它，比像素硬）
(() => {
  const tasks = document.getElementById("tasks");
  const docs = document.getElementById("docs");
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
  });
})()
