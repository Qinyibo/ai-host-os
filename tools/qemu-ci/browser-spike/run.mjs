#!/usr/bin/env node
// 浏览器内存账 spike：单 Chromium + 裸 CDP + N 个隔离 BrowserContext。
// 只做测量，不实现 /ai/browser/* 业务。
//
// 环境变量：N=20 URL=... CDP_PORT=9333 OUT=...

import { spawn } from "node:child_process";
import { writeFileSync, mkdirSync, readFileSync, readdirSync } from "node:fs";
import { setTimeout as sleep } from "node:timers/promises";

const N = Number(process.env.N ?? 20);
const TARGET_URL = process.env.URL ?? "https://play.grafana.org/dashboards";
const PORT = Number(process.env.CDP_PORT ?? 9333);
const OUT = process.env.OUT ?? "/var/lib/ai-host/browser-spike/result.json";
const CHROME = process.env.CHROME ?? "/opt/chromium/chrome-linux/headless_shell";
const USER_DIR = "/tmp/browser-spike-profile";

mkdirSync(OUT.replace(/\/[^/]+$/, ""), { recursive: true });

const log = (...a) => console.error("[spike]", ...a);

function meminfo() {
  const text = readFileSync("/proc/meminfo", "utf8");
  const get = (k) => Number(new RegExp(`^${k}:\\s+(\\d+)`, "m").exec(text)?.[1] ?? 0) / 1024;
  const total = get("MemTotal"), available = get("MemAvailable");
  return { total, available, used: Math.round(total - available) };
}

/** 所有 headless_shell 进程的 RSS 之和（MB） */
function chromeRssMb() {
  let sum = 0;
  for (const pid of readdirSync("/proc").filter((d) => /^\d+$/.test(d))) {
    try {
      const cmd = readFileSync(`/proc/${pid}/cmdline`, "utf8");
      if (!cmd.includes("headless_shell")) continue;
      const status = readFileSync(`/proc/${pid}/status`, "utf8");
      const m = /^VmRSS:\s+(\d+) kB/m.exec(status);
      if (m) sum += Number(m[1]) / 1024;
    } catch { /* 进程退出 */ }
  }
  return Math.round(sum);
}

async function cgroupMemMb(dir) {
  try { return Math.round(Number(readFileSync(`${dir}/memory.current`, "utf8").trim()) / 1048576); }
  catch { return null; }
}

async function main() {
  const base = meminfo();
  log("launch", CHROME, "port", PORT);
  const child = spawn(CHROME, [
    `--remote-debugging-port=${PORT}`,
    `--user-data-dir=${USER_DIR}`,
    "--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage",
    "--disable-background-networking", "--disable-features=Translate",
    "--headless", "about:blank",
  ], { stdio: ["ignore", "ignore", "pipe"] });
  const childErr = [];
  child.stderr.on("data", (d) => { childErr.push(d.toString()); if (childErr.length > 50) childErr.shift(); });
  child.on("exit", (code, sig) => { log("chromium exited", code, sig, childErr.slice(-5).join("")); });

  let version = null;
  for (let i = 0; i < 150; i++) {
    try { version = await (await fetch(`http://127.0.0.1:${PORT}/json/version`)).json(); break; }
    catch { await sleep(200); }
  }
  if (!version) {
    writeFileSync(OUT.replace(/\.json$/, ".err.txt"),
      `CDP 未就绪\n\nchromium stderr:\n${childErr.join("")}\n`);
    throw new Error("CDP 未就绪");
  }

  const ws = new WebSocket(version.webSocketDebuggerUrl);
  await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
  let seq = 0; const pending = new Map();
  ws.onmessage = (ev) => {
    const m = JSON.parse(ev.data);
    if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); }
  };
  const send = (method, params = {}, sessionId) => new Promise((resolve, reject) => {
    const id = ++seq;
    pending.set(id, (m) => (m.error ? reject(new Error(`${method}: ${m.error.message}`)) : resolve(m.result)));
    ws.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
  });

  const afterLaunch = meminfo();
  const rssAfterLaunch = chromeRssMb();

  const created = [];
  for (let i = 1; i <= N; i++) {
    const { browserContextId } = await send("Target.createBrowserContext", { disposeOnDetach: false });
    const { targetId } = await send("Target.createTarget", { url: TARGET_URL, browserContextId });
    created.push({ i, browserContextId, targetId });
    if (i % 5 === 0) log("opened", i, "used", meminfo().used);
  }
  await sleep(Number(process.env.SETTLE_MS ?? 20000));

  // 验证页面真的加载了（拿 title / DOM 节点数 / 资源数）
  const sample = [];
  for (const c of created.slice(0, 3)) {
    try {
      const { sessionId } = await send("Target.attachToTarget", { targetId: c.targetId, flatten: true });
      c.sessionId = sessionId;
      const r = await send("Runtime.evaluate", {
        expression: "JSON.stringify({title:document.title, nodes:document.querySelectorAll('*').length, resources:performance.getEntriesByType('resource').length, url:location.href})",
        returnByValue: true,
      }, sessionId);
      sample.push(JSON.parse(r.result.value || "{}"));
    } catch (e) { sample.push({ error: e.message }); }
  }
  const loaded = meminfo();
  const rssLoaded = chromeRssMb();

  // 样本有效性：必须是 http(s) 页面且加载了资源，否则整个 spike 判定 INVALID
  const validPages = sample.filter(
    (s) => typeof s.url === "string" && /^https?:/.test(s.url) && Number(s.resources) > 0);
  const valid = validPages.length === sample.length && sample.length > 0;
  if (!valid) {
    const bad = {
      valid: false,
      reason: "采样页面不是真实 http(s) 页面（chrome-error 或资源为 0）",
      page_sample: sample,
      target_url: TARGET_URL,
      baseline_used_mb: base.used,
      used_after_load_mb: loaded.used,
    };
    writeFileSync(OUT, JSON.stringify(bad, null, 2));
    console.log(JSON.stringify(bad));
    try { child.kill("SIGKILL"); } catch {}
    process.exit(1);
  }

  // 冻结：CDP 用 Page.setWebLifecycleState(frozen)
  let frozen_ok = 0;
  for (const c of created) {
    try {
      let sid = c.sessionId;
      if (!sid) sid = (await send("Target.attachToTarget", { targetId: c.targetId, flatten: true })).sessionId;
      await send("Page.enable", {}, sid);
      await send("Page.setWebLifecycleState", { state: "frozen" }, sid);
      c.sessionId = sid; frozen_ok++;
    } catch (e) { if (c.i <= 2) log("freeze fail", c.i, e.message); }
  }
  await sleep(4000);
  const frozen = meminfo();
  const rssFrozen = chromeRssMb();

  // 唤醒：第一个 context 拉回 active 并计时
  let wake_ms = null;
  if (created[0]?.sessionId) {
    const t0 = Date.now();
    await send("Page.setWebLifecycleState", { state: "active" }, created[0].sessionId).catch(() => {});
    await send("Runtime.evaluate", { expression: "1", returnByValue: true }, created[0].sessionId).catch(() => {});
    wake_ms = Date.now() - t0;
  }
  await sleep(1500);
  const afterWake = meminfo();

  // 驱逐：销毁全部 context
  for (const c of created) {
    await send("Target.disposeBrowserContext", { browserContextId: c.browserContextId }).catch(() => {});
  }
  await sleep(5000);
  const evicted = meminfo();
  const rssEvicted = chromeRssMb();

  // 重建：新建 1 个 context 打开同一页面
  const t1 = Date.now();
  const { browserContextId: rbCtx } = await send("Target.createBrowserContext", { disposeOnDetach: false });
  await send("Target.createTarget", { url: TARGET_URL, browserContextId: rbCtx });
  await sleep(3000);
  const rebuild_ms = Date.now() - t1;
  const rebuilt = meminfo();

  const result = {
    target_url: TARGET_URL,
    contexts_requested: N,
    contexts_created: created.length,
    page_sample: sample,
    valid,
    frozen_ok,
    baseline_used_mb: base.used,
    used_after_launch_mb: afterLaunch.used,
    used_after_load_mb: loaded.used,
    used_after_freeze_mb: frozen.used,
    used_after_wake_mb: afterWake.used,
    used_after_evict_mb: evicted.used,
    used_after_rebuild_mb: rebuilt.used,
    chromium_base_mb: afterLaunch.used - base.used,
    delta_load_mb: loaded.used - afterLaunch.used,
    per_context_mb: Math.round((loaded.used - afterLaunch.used) / N * 10) / 10,
    freeze_saved_mb: loaded.used - frozen.used,
    evict_freed_mb: frozen.used - evicted.used,
    wake_ms,
    rebuild_ms,
    chrome_rss: { launch: rssAfterLaunch, load: rssLoaded, frozen: rssFrozen, evicted: rssEvicted },
    cgroup_ai_browser_mb: await cgroupMemMb("/sys/fs/cgroup/ai-browser.slice"),
  };
  writeFileSync(OUT, JSON.stringify(result, null, 2));
  console.log(JSON.stringify(result));
  try { child.kill("SIGKILL"); } catch {}
  process.exit(0);
}

main().catch((e) => { console.error("SPIKE_ERROR", e.message); process.exit(1); });
