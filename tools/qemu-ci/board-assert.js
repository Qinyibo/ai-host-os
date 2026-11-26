// board-assert.js —— 待机看板的语义断言（在 kiosk 页面里执行，结果由 cdp-eval.mjs 打印）
// 为什么要有它：像素差只证明「画面变了」，证明不了「看板真的是独立一层」。
//   1) body 上真的有 board-on 类
//   2) 任务面板 / 启动面板 / 系统栏三者 computed visibility === 'hidden'
//   3) 看板的大号 0 与「运行中」在可见 DOM 里（不是 hidden 也不是空文本）
(() => {
  const vis = (sel) => {
    const el = document.querySelector(sel);
    if (!el) return "missing";
    return getComputedStyle(el).visibility;
  };
  const num = document.getElementById("amb-running");
  const label = document.querySelector(".ambient-label");
  const amb = document.getElementById("ambient");
  return JSON.stringify({
    board_on: document.body.classList.contains("board-on"),
    ambient_shown: !!(amb && !amb.hidden),
    desk: vis(".desk"),
    startmenu: vis(".startmenu"),
    bar: vis(".bar"),
    num: num ? num.textContent.trim() : "",
    label: label ? label.textContent.trim() : "",
  });
})()
