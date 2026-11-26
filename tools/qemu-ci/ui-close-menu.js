// ui-close-menu.js —— 收起开始菜单但**不收起面板**。
// 为什么不能按 F1：layer 模式下 F1 被 sway 抢去切面板（bindsym F1 exec ai-panel.sh toggle），
// 页面收不到；Esc 又会被页面当成「收起面板」。所以直接调页面自己的 toggleStart(false)。
(() => {
  toggleStart(false);
  const m = document.getElementById("startmenu");
  return JSON.stringify({ start_hidden: m ? m.hidden : null });
})()
