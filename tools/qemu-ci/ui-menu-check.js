// ui-menu-check.js —— 面板展开后：开始菜单是否真的打开了（CDP 读真实 DOM）
//
// 「图标被裁掉」这条判据也挂在这里：菜单放不下时必须是**可滚动的**（overflow-y: scroll/auto），
// 不是被面板底边切掉就没了。所以要同时给出磁贴总数、滚动区高度、以及能不能滚。
(() => {
  const m = document.getElementById("startmenu");
  const ai = document.getElementById("ai-input");
  const apps = document.getElementById("sm-apps");
  const tiles = apps ? Array.from(apps.querySelectorAll(".sm-app")) : [];
  const cs = apps ? getComputedStyle(apps) : null;
  // 最后一个磁贴的可达性：它必须在滚动内容里（scrollHeight 覆盖它），滚到底后可见
  const last = tiles.length ? tiles[tiles.length - 1] : null;
  return JSON.stringify({
    start_hidden: m ? m.hidden : null,
    has_ai_input: !!ai,
    app_tiles: apps ? apps.querySelectorAll(".sm-app").length : 0,
    capsule: document.body.classList.contains("capsule-mode"),
    width: window.innerWidth,
    height: window.innerHeight,
    menu_scroll: apps ? {
      client: apps.clientHeight,
      scroll: apps.scrollHeight,
      overflow_y: cs ? cs.overflowY : null,
      scrollable: apps.scrollHeight > apps.clientHeight + 1,
      // 最后一个磁贴的底边**相对滚动容器**（offsetTop 的 offsetParent 是外层 .startmenu，
      // 直接拿它和 scrollHeight 比会假失败：711 vs 645 就是踩的这个坑）
      last_tile_bottom: last ? (last.offsetTop + last.offsetHeight - apps.offsetTop) : null,
    } : null,
    menu_app_count: tiles.length,
    // 滚动提示：「还有 N 个 · 滚动查看」是否显示（溢出时必须有，否则等于"被裁掉就没了"）
    menu_more_hidden: (() => { const e = document.getElementById("sm-more"); return e ? e.hidden : null; })(),
    menu_more_text: (() => { const e = document.getElementById("sm-more"); return e ? (e.textContent || "").trim() : ""; })(),
  });
})()
