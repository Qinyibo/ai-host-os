// A1+A3 端到端断言（strict flag 打开时跑，走池的真实路径）
//   new_space(url=/h1) → 页面内写 localStorage → ctl{evict} → ctl{restore} → 页面内采集
// 断言四项：navigator.language / screen / 时区 / localStorage；并要求"同一 space 重建后一致"。
import fs from "node:fs";

const CDP_PORT = Number(process.env.CDP_PORT || 9334);
const PROBE = process.env.PROBE_ORIGIN || "http://127.0.0.1:18090";
const DIR = process.env.H2_DIR || "/tmp/h2";
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function waitJson(p, pred, tries = 150) {
  for (let i = 0; i < tries; i++) {
    try { const d = JSON.parse(fs.readFileSync(p, "utf8")); if (!pred || pred(d)) return d; } catch {}
    await sleep(200);
  }
  return null;
}
const writeJson = (p, o) => fs.writeFileSync(p, JSON.stringify(o) + "\n");

class Cdp {
  constructor(url) { this.url = url; this.id = 0; this.pending = new Map(); }
  async open() {
    this.ws = new WebSocket(this.url);
    await new Promise((res, rej) => { this.ws.onopen = res; this.ws.onerror = () => rej(new Error("CDP WS 失败")); });
    this.ws.onmessage = (ev) => {
      const m = JSON.parse(ev.data);
      if (!m.id) return;
      const p = this.pending.get(m.id);
      if (!p) return;
      this.pending.delete(m.id);
      if (m.error) p.rej(new Error(JSON.stringify(m.error))); else p.res(m.result);
    };
  }
  send(method, params = {}, sessionId) {
    const id = ++this.id;
    const msg = { id, method, params };
    if (sessionId) msg.sessionId = sessionId;
    this.ws.send(JSON.stringify(msg));
    return new Promise((res, rej) => this.pending.set(id, { res, rej }));
  }
  close() { try { this.ws.close(); } catch {} }
}

async function attachPage(cdp, urlFragment) {
  const { targetInfos } = await cdp.send("Target.getTargets");
  const page = targetInfos.filter((t) => t.type === "page" && String(t.url).includes(urlFragment)).pop();
  if (!page) return null;
  const { sessionId } = await cdp.send("Target.attachToTarget", { targetId: page.targetId, flatten: true });
  return { targetId: page.targetId, sessionId, url: page.url };
}

async function evalIn(cdp, sessionId, expression) {
  const r = await cdp.send("Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true }, sessionId);
  if (r && r.exceptionDetails) throw new Error(JSON.stringify(r.exceptionDetails).slice(0, 200));
  return r && r.result ? r.result.value : null;
}

const READ = `JSON.stringify({
  ua: navigator.userAgent,
  lang: navigator.language,
  languages: (navigator.languages || []).join(','),
  tz: Intl.DateTimeFormat().resolvedOptions().timeZone,
  screen: screen.width + 'x' + screen.height,
  ls: localStorage.getItem('a1_probe'),
  origin: location.origin,
})`;

// tzdata 别名 → ICU 规范化名（strict 模式下时区表已无别名，这里保留映射做兜底说明）
const TZ_ALIAS = { "Asia/Harbin": "Asia/Shanghai", "Asia/Chongqing": "Asia/Shanghai" };
const canon = (tz) => TZ_ALIAS[tz] || tz;

async function main() {
  const out = { phase: "a1a3", at: new Date().toISOString(), probe_origin: PROBE, steps: {} };
  const ver = await (async () => {
    for (let i = 0; i < 100; i++) {
      try { return await (await fetch(`http://127.0.0.1:${CDP_PORT}/json/version`)).json(); } catch { await sleep(200); }
    }
    return null;
  })();
  out.chromium = ver ? { Browser: ver.Browser, ProtocolVersion: ver["Protocol-Version"] } : null;
  if (!ver) { fs.writeFileSync(`${DIR}/a1a3-raw.json`, JSON.stringify({ ...out, fatal: "CDP 未就绪" }, null, 2)); process.exit(2); }

  const cdp = new Cdp(ver.webSocketDebuggerUrl);
  await cdp.open();

  // 1) 新建空间（走真实入口 /ai/browser/new_space）
  const target = `${PROBE}/h1?mode=read`;
  writeJson("/ai/browser/new_space", { url: target, mode: "headless", owner_task_id: "t01" });
  const created = await waitJson("/ai/browser/new_space", (d) => d && (d.space_id || d.error));
  out.steps.create = created;
  const sid = created && created.space_id;
  if (!sid) {
    fs.writeFileSync(`${DIR}/a1a3-raw.json`, JSON.stringify({ ...out, fatal: "new_space 失败" }, null, 2));
    process.exit(3);
  }

  // 2) 读空间 meta（内含池子实际应用的 fingerprint）
  const meta1 = await waitJson(`/ai/browser/spaces/${sid}/meta`, null, 30);
  out.steps.meta_after_create = meta1;
  const fp = (meta1 && meta1.fingerprint) || {};

  await sleep(1500);
  const page1 = await attachPage(cdp, "18090");
  out.steps.page_after_create = page1;
  let before = null;
  if (page1) {
    before = JSON.parse(await evalIn(cdp, page1.sessionId, READ));
    // 写 localStorage（在目标 origin 上）
    await evalIn(cdp, page1.sessionId, "localStorage.setItem('a1_probe','LS-A1'); 'ok'");
    await sleep(300);
    before = JSON.parse(await evalIn(cdp, page1.sessionId, READ));
  }
  out.steps.before_evict = before;

  // 3) 驱逐
  writeJson(`/ai/browser/spaces/${sid}/ctl`, { op: "evict" });
  const evicted = await waitJson(`/ai/browser/spaces/${sid}/meta`, (d) => d && d.state === "evicted");
  out.steps.evict = { state: evicted && evicted.state, at: new Date().toISOString() };

  const lsFile = `/var/lib/ai-host/browser/spaces/${sid}.localstorage.json`;
  let lsDoc = null;
  try { lsDoc = JSON.parse(fs.readFileSync(lsFile, "utf8")); } catch {}
  out.steps.localstorage_export_file = { path: lsFile, exists: !!lsDoc, content: lsDoc };

  // 4) 恢复
  writeJson(`/ai/browser/spaces/${sid}/ctl`, { op: "restore" });
  const restored = await waitJson(`/ai/browser/spaces/${sid}/meta`, (d) => d && d.state && d.state !== "evicted");
  out.steps.restore = { state: restored && restored.state, at: new Date().toISOString() };
  await sleep(2500);

  const page2 = await attachPage(cdp, "18090");
  out.steps.page_after_restore = page2;
  let after = null;
  if (page2) after = JSON.parse(await evalIn(cdp, page2.sessionId, READ));
  out.steps.after_restore = after;

  // 5) 断言
  const expLang = String(fp.acceptLanguage || "").split(",")[0];
  const expScreen = fp.width && fp.height ? `${fp.width}x${fp.height}` : null;
  const expTz = fp.timezoneId ? canon(fp.timezoneId) : null;
  out.assertions = {
    language_ok: Boolean(after && after.lang === expLang && after.lang !== "en-US@posix"),
    screen_ok: Boolean(after && expScreen && after.screen === expScreen),
    timezone_ok: Boolean(after && expTz && canon(after.tz) === expTz),
    localstorage_restored: Boolean(after && after.ls === "LS-A1"),
    localstorage_exported_file: Boolean(lsDoc && JSON.stringify(lsDoc).includes("a1_probe")),
    stable_across_rebuild: Boolean(before && after && before.ua === after.ua && canon(before.tz) === canon(after.tz) && before.screen === after.screen),
    fingerprint_from_meta: fp,
    expected: { language: expLang, screen: expScreen, timezone: expTz },
    observed: after,
    observed_before: before,
  };
  out.ok = Object.values(out.assertions).filter((v) => typeof v === "boolean").every(Boolean);

  fs.writeFileSync(`${DIR}/a1a3-raw.json`, JSON.stringify(out, null, 2));
  console.log(JSON.stringify({ ok: out.ok, assertions: out.assertions }, null, 2));
  cdp.close();
}

main().catch((e) => {
  try { fs.writeFileSync(`${DIR}/a1a3-raw.json`, JSON.stringify({ phase: "a1a3", fatal: String(e?.stack || e) }, null, 2)); } catch {}
  process.exit(1);
});
