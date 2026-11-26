// readability-check.js —— 交付截图可读性判据（03/04/06 幕用）
//
// 起因：2026-11-26 的三张交付图里，面板正文整片发白——CSS 的
// `body.start-on .desk{opacity:.55}` 把整页压到 55%，而底栏正常，肉眼几乎读不出来。
//
// 这条判据只盯**页面级**压暗，不盯组件自己的设计性淡化：
//   ① desk_chain_opacity = `.desk` 及其所有祖先（html/body）的 opacity 乘积，必须 ≈1；
//      （`.step.todo{opacity:.7}` 这类「未完成步骤淡一点」是设计，不算，单独作为 info 报出来）
//   ② 正文主色（= --ink）对背景的 WCAG 对比度 ≥ 4.5，次要文字（--muted）≥ 3.0；
//   ③ body 上不许残留 start-on 类。
(() => {
  const rootCS = getComputedStyle(document.documentElement);
  const varOf = (n) => rootCS.getPropertyValue(n).trim();
  const ink = varOf('--ink');

  const parse = (c) => {
    if (!c) return { r: 0, g: 0, b: 0, a: 0 };
    c = c.trim();
    if (c[0] === '#') {
      let h = c.slice(1);
      if (h.length === 3) h = h.split('').map((x) => x + x).join('');
      if (h.length < 6) return { r: 0, g: 0, b: 0, a: 0 };
      return { r: parseInt(h.slice(0, 2), 16), g: parseInt(h.slice(2, 4), 16), b: parseInt(h.slice(4, 6), 16), a: 1 };
    }
    const m = c.match(/[\d.]+/g);
    if (!m) return { r: 0, g: 0, b: 0, a: 0 };
    return { r: +m[0], g: +m[1], b: +m[2], a: m.length > 3 ? +m[3] : 1 };
  };
  const lum = ({ r, g, b }) => {
    const f = (v) => { v /= 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); };
    return 0.2126 * f(r) + 0.7152 * f(g) + 0.0722 * f(b);
  };
  const ratio = (a, b) => {
    const L1 = Math.max(lum(a), lum(b)), L2 = Math.min(lum(a), lum(b));
    return (L1 + 0.05) / (L2 + 0.05);
  };
  const bgOf = (el) => {
    for (let e = el; e; e = e.parentElement) {
      const p = parse(getComputedStyle(e).backgroundColor);
      if (p.a > 0.05) return p;
    }
    return { r: 255, g: 255, b: 255, a: 1 };
  };
  const chain = (el) => {
    let k = 1;
    for (let e = el; e; e = e.parentElement) {
      const o = parseFloat(getComputedStyle(e).opacity);
      if (!Number.isNaN(o)) k *= o;
    }
    return k;
  };
  const inkCMYK = parse(ink);
  const sameInk = (c) => inkCMYK && Math.abs(c.r - inkCMYK.r) < 8 && Math.abs(c.g - inkCMYK.g) < 8 && Math.abs(c.b - inkCMYK.b) < 8;

  // 叠加层检测：computed 颜色/透明度都正常、但画面被一层半透明白纱盖住时，上面的断言全过、
  // 肉眼却读不出来（2026-11-26 就是这样：.capsule 的 display:flex 压掉了 [hidden]，
  // 展开态还铺着一层 rgba(255,255,255,.92)）。所以这里用 elementFromPoint 采样：
  // 面板可视区里真正接住点击的最上层元素，必须不是胶囊/遮罩。
  const cap = document.getElementById('capsule');
  let capHits = 0, capHitsAt = [], probes = 0;
  const vw = window.innerWidth, vh = window.innerHeight;
  for (let iy = 1; iy <= 4; iy++) {
    for (let ix = 1; ix <= 5; ix++) {
      const x = Math.round(vw * ix / 6), y = Math.round(vh * iy / 5);
      const top = document.elementFromPoint(x, y);
      if (!top) continue;
      probes++;
      if (cap && (top === cap || cap.contains(top))) { capHits++; capHitsAt.push([x, y]); }
    }
  }

  // 页面级：.desk（面板正文容器）的祖先链
  const desk = document.querySelector('.desk') || document.body;
  const deskChain = chain(desk);

  // 组件级 info：某个元素自身的设计性 opacity（不算失败）
  const nodes = Array.from(document.querySelectorAll(
    '#tasks *, #docs *, #empty, .card, .field, .act, .step, .badge, .sm-cat, .sm-app'
  ));
  let selfMin = 1, selfSel = '';
  let inkMin = null, inkSel = '';
  let allMin = null, allSel = '';
  let sampled = 0;
  for (const el of nodes) {
    const txt = (el.textContent || '').trim();
    if (!txt || el.offsetParent === null) continue;
    const cs = getComputedStyle(el);
    const col = parse(cs.color);
    if (col.a < 0.05) continue;
    sampled++;
    const so = parseFloat(cs.opacity);
    if (!Number.isNaN(so) && so < selfMin) { selfMin = so; selfSel = (el.className || el.tagName).toString().slice(0, 30) + ':' + txt.slice(0, 12); }
    const r = ratio(col, bgOf(el));
    if (allMin === null || r < allMin) { allMin = r; allSel = (el.className || el.tagName).toString().slice(0, 30) + ':' + txt.slice(0, 12); }
    if (sameInk(col) && (inkMin === null || r < inkMin)) { inkMin = r; inkSel = (el.className || el.tagName).toString().slice(0, 30) + ':' + txt.slice(0, 12); }
  }
  // 关键文字：这几处必须**自身**就是实色（computed opacity 恰好字符串 "1"），而且点上去命中的
  // 就是它自己（不是被某层纱盖住）。这是 2026-11-26「面板正文发白」返工两次后定的硬判据：
  // 只测祖先链不够——遮罩层不会改祖先的 opacity，但会把正文盖成 20% 观感。
  const keyTexts = ['允许读取', '保存位置', '交还 AI 继续', 'order submitted after human verification'];
  const allEls = Array.from(document.querySelectorAll('*'));
  const keyInfo = keyTexts.map((t) => {
    const el = allEls.find((e) => e.children.length === 0 && (e.textContent || '').trim() === t);
    if (!el) return { text: t, found: false };
    const cs = getComputedStyle(el);
    const r = el.getBoundingClientRect();
    const px = Math.round(r.x + Math.min(8, Math.max(2, r.width / 2)));
    const py = Math.round(r.y + r.height / 2);
    const top = document.elementFromPoint(px, py);
    return {
      text: t, found: true,
      opacity: cs.opacity, filter: cs.filter, blend: cs.mixBlendMode, visibility: cs.visibility,
      chain: +chain(el).toFixed(3),
      covered: !(top === el || el.contains(top)),
      top: top ? (top.className || top.tagName).toString().slice(0, 30) : null
    };
  });

  // 动画：面板区里如果还挂着没结束时长的动画（尤其 animation-fill-mode:forwards 被打断停在中间帧），
  // 截出来的就是中间态。settled 的 UI 这里应该是空的。
  const panelRoots = ['.panel', '.desk', '#tasks', '#docs'].map((s) => document.querySelector(s)).filter(Boolean);
  const anims = (document.getAnimations ? document.getAnimations() : [])
    .filter((a) => a.playState !== 'finished')
    .map((a) => {
      const tgt = a.effect && a.effect.target;
      const inPanel = tgt && panelRoots.some((r) => r === tgt || r.contains(tgt));
      const timing = a.effect && a.effect.getComputedTiming ? a.effect.getComputedTiming() : {};
      return { name: a.animationName || a.transitionProperty || '?', state: a.playState, fill: timing.fill || '?', in_panel: !!inPanel };
    });

  return JSON.stringify({
    sampled,
    start_on: document.body.classList.contains('start-on'),
    capsule_display: cap ? getComputedStyle(cap).display : 'n/a',
    capsule_hidden: cap ? !!cap.hidden : 'n/a',
    capsule_hits: capHits, capsule_probes: probes, capsule_hits_at: capHitsAt.slice(0, 3),
    desk_opacity: getComputedStyle(desk).opacity,
    desk_chain_opacity: +deskChain.toFixed(3),
    self_opacity_min: +selfMin.toFixed(3), self_opacity_el: selfSel,
    contrast_ink_min: inkMin === null ? null : +inkMin.toFixed(2), contrast_ink_el: inkSel,
    contrast_all_min: allMin === null ? null : +allMin.toFixed(2), contrast_all_el: allSel,
    key_texts: keyInfo,
    animations: anims,
    ink_var: ink,
  });
})()
