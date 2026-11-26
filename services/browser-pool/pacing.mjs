// pacing.mjs —— 行为节奏（BROWSER-POLICY.md §4）
//
// 风控看的不只是 headless/headed，还看操作节奏：瞬移式点击、0ms 间隔输入、
// 一次滚到底，都是脚本特征。这里只做「像真人一样慢」，不做任何指纹伪造。
//
// 用法：
//   import { humanPause, scrollSteps } from "./pacing.mjs";
//   await humanPause();                // 点击/输入前后：200–1200ms 抖动
//   for (const dy of scrollSteps(1200)) await scroll(dy);

export function humanPauseMs() {
  return 200 + Math.floor(Math.random() * 1001); // 200–1200ms
}

export async function humanPause(label = "") {
  const ms = humanPauseMs();
  await new Promise((r) => setTimeout(r, ms));
  return { label, ms };
}

// 一次滚动拆成小步：每步 200–400px，步间抖动
export function scrollSteps(total, stepPx = 300) {
  const out = [];
  let left = Math.abs(total);
  const sign = total < 0 ? -1 : 1;
  while (left > 0) {
    const s = Math.min(left, stepPx + Math.floor(Math.random() * 101) - 50);
    out.push(sign * Math.max(50, s));
    left -= s;
  }
  return out;
}

// 每页至少一次「真实等待」：等 load/网络静默，而不是固定 sleep
export async function settle(predicate, { timeoutMs = 15000, intervalMs = 250 } = {}) {
  const t0 = Date.now();
  while (Date.now() - t0 < timeoutMs) {
    try { if (await predicate()) return { ok: true, ms: Date.now() - t0 }; } catch {}
    await new Promise((r) => setTimeout(r, intervalMs));
  }
  return { ok: false, ms: Date.now() - t0 };
}
