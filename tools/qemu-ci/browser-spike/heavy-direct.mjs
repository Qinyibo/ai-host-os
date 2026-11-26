// heavy-direct.mjs —— 重站点内存实测（直连 headless_shell CDP，绕开 /ai 回执）
// 用法：node heavy-direct.mjs <site> [tabs=6] [settleSec=60]
// 输出一行 JSON：{site, tabs, nodes, resources, pss_samples:[...], pss_median}
import { spawnSync } from "node:child_process";

const site = process.argv[2];
const TABLES = Number(process.argv[3] ?? 6);
const SETTLE = Number(process.argv[4] ?? 60);

const CDP_PORT = Number(process.env.CDP_PORT ?? 9334);
const wsUrl = (await (await fetch(`http://127.0.0.1:${CDP_PORT}/json/version`)).json()).webSocketDebuggerUrl;
const ws = new WebSocket(wsUrl);
await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });

let seq = 0;
const pending = new Map();
ws.onmessage = (ev) => {
  const m = JSON.parse(ev.data);
  if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); }
};
function send(method, params = {}, sessionId) {
  const id = ++seq;
  return new Promise((resolve, reject) => {
    const t = setTimeout(() => { pending.delete(id); reject(new Error("TIMEOUT " + method)); }, 60000);
    pending.set(id, (m) => { clearTimeout(t); m.error ? reject(new Error(method + ": " + m.error.message)) : resolve(m.result); });
    ws.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
  });
}

function pssMb() {
  const match = process.env.PSS_MATCH ?? "headless_shell"; // headed 用 /opt/chromium-full 或 chrome-linux/chrome
  const script = `for d in /proc/[0-9]*; do c=$(tr '\\0' ' ' < $d/cmdline 2>/dev/null); case "$c" in *${match}*) awk '/^Pss:/{print $2}' $d/smaps_rollup 2>/dev/null;; esac; done | awk '{s+=$1} END{printf "%.1f", s/1024}'`;
  const r = spawnSync("bash", ["-c", script], { encoding: "utf8" });
  return Number(r.stdout.trim() || 0);
}

const contexts = [];
const sessions = [];
for (let i = 0; i < TABLES; i++) {
  const { browserContextId } = await send("Target.createBrowserContext", { disposeOnDetach: false });
  const { targetId } = await send("Target.createTarget", { url: "about:blank", browserContextId });
  const { sessionId } = await send("Target.attachToTarget", { targetId, flatten: true });
  contexts.push(browserContextId); sessions.push(sessionId);
  try { await send("Page.navigate", { url: site }, sessionId); } catch (e) { /* 重站点导航慢，允许 */ }
}

await new Promise((r) => setTimeout(r, SETTLE * 1000));

let nodes = 0, resources = 0;
try {
  const r = await send("Runtime.evaluate", {
    expression: "JSON.stringify({n:document.querySelectorAll('*').length,r:performance.getEntriesByType('resource').length,t:document.title,u:location.href})",
    returnByValue: true,
  }, sessions[0]);
  const d = JSON.parse(r.result.value || "{}");
  nodes = d.n ?? 0; resources = d.r ?? 0;
  var title = d.t, finalUrl = d.u;
} catch { var title = "", finalUrl = ""; }

const samples = [];
for (let i = 0; i < 3; i++) { samples.push(pssMb()); await new Promise((r) => setTimeout(r, 10000)); }
samples.sort((a, b) => a - b);

console.log(JSON.stringify({
  site, tabs: TABLES, settle_s: SETTLE, nodes, resources, title, final_url: finalUrl,
  pss_samples: samples, pss_median: samples[1],
}));

for (const c of contexts) await send("Target.disposeBrowserContext", { browserContextId: c }).catch(() => {});
ws.close();
