// H3 spike：指纹稳定且自洽 —— 按 profile_id 派生，同一 profile 重建两次，页面内采集必须逐项一致。
//
// 判据只认"页面内采集"（Runtime.evaluate 读页面里的 navigator/Intl/screen/WebGL）。
// 第一轮已经抓出两个"CDP 返回 ok 但页面没变"的假成功：时区、屏幕。这里加三种跑法定位修法：
//   A_before     应用覆盖 → 导航（我第一轮的顺序）
//   A_after      导航 → 应用覆盖（池现在的实际顺序 ai-browserd.mjs:683）
//   A_fix        导航 → 应用覆盖 + setDeviceMetricsOverride 带 screenWidth/screenHeight
// 再用 A_fix 的配置重建一次（B_fix）证明稳定性；C 换指纹证明采集器敏感；D 不覆盖证明差异来自覆盖。
import fs from "node:fs";
import crypto from "node:crypto";

const CDP_PORT = Number(process.env.CDP_PORT || 9336);
const DIR = process.env.H2_DIR || "/tmp/h2";
const ORIGIN = `http://127.0.0.1:${process.env.H1_PORT || 18090}`;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// 与 services/browser-pool/ai-browserd.mjs:137 fingerprintFor 同算法，入参改为 profile_id
function fingerprintFor(profile_id) {
  const h = crypto.createHash("sha256").update(profile_id).digest();
  const uaVersions = ["131.0.6778.33", "130.0.6723.58", "129.0.6668.70"];
  const langs = ["zh-CN,zh;q=0.9", "zh-CN,zh;q=0.8,en;q=0.6", "zh-Hans-CN,zh;q=0.9"];
  const tzs = ["Asia/Shanghai", "Asia/Chongqing", "Asia/Harbin"];
  const sizes = [[1366, 768], [1440, 900], [1536, 864], [1920, 1080], [1600, 900]];
  const pick = (arr, i) => arr[h[i] % arr.length];
  const ver = pick(uaVersions, 0);
  return {
    userAgent: `Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/${ver} Safari/537.36`,
    acceptLanguage: pick(langs, 1),
    timezoneId: pick(tzs, 2),
    width: pick(sizes, 3)[0],
    height: pick(sizes, 3)[1],
  };
}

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

async function version() {
  for (let i = 0; i < 150; i++) {
    try { return await (await fetch(`http://127.0.0.1:${CDP_PORT}/json/version`)).json(); } catch { await sleep(200); }
  }
  return null;
}

async function evalIn(cdp, sessionId, expression) {
  const r = await cdp.send("Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true }, sessionId);
  if (r && r.exceptionDetails) throw new Error("页面异常: " + JSON.stringify(r.exceptionDetails).slice(0, 200));
  return r && r.result ? r.result.value : null;
}

async function waitFor(cdp, sessionId, predicate, tries = 60) {
  for (let i = 0; i < tries; i++) {
    try { if (await evalIn(cdp, sessionId, `Boolean(${predicate})`)) return true; } catch {}
    await sleep(200);
  }
  return false;
}

// 实时采集（不用 window.__fp，避免页面上缓存的是覆盖前的值）
const LIVE = `(async () => {
  const c = document.createElement('canvas'); c.width = 200; c.height = 50;
  const g = c.getContext('2d');
  g.textBaseline = 'top'; g.font = '14px Arial';
  g.fillStyle = '#f60'; g.fillRect(0, 0, 200, 50);
  g.fillStyle = '#069'; g.fillText('AIHOST-fp', 2, 2);
  const canvas = c.toDataURL().slice(-64);
  let webgl = {};
  try {
    const glc = document.createElement('canvas').getContext('webgl');
    const ext = glc.getExtension('WEBGL_debug_renderer_info');
    webgl = { vendor: glc.getParameter(ext.UNMASKED_VENDOR_WEBGL), renderer: glc.getParameter(ext.UNMASKED_RENDERER_WEBGL) };
  } catch (e) { webgl = { error: String(e) }; }
  return JSON.stringify({
    ua: navigator.userAgent,
    lang: navigator.language,
    languages: (navigator.languages || []).join(','),
    tz: Intl.DateTimeFormat().resolvedOptions().timeZone,
    screen: screen.width + 'x' + screen.height,
    inner: innerWidth + 'x' + innerHeight,
    dpr: devicePixelRatio,
    canvas, webgl,
    hc: navigator.hardwareConcurrency,
    platform: (navigator.userAgentData && navigator.userAgentData.platform) || navigator.platform || null,
  });
})()`;

async function applyFp(cdp, sessionId, fp, fixScreen) {
  const replies = {};
  replies.userAgent = await cdp.send("Network.setUserAgentOverride", { userAgent: fp.userAgent, acceptLanguage: fp.acceptLanguage }, sessionId)
    .then(() => "ok").catch((e) => String(e.message || e));
  replies.timezone = await cdp.send("Emulation.setTimezoneOverride", { timezoneId: fp.timezoneId }, sessionId)
    .then(() => "ok").catch((e) => String(e.message || e));
  const metrics = { width: fp.width, height: fp.height, deviceScaleFactor: 1, mobile: false };
  if (fixScreen) { metrics.screenWidth = fp.width; metrics.screenHeight = fp.height; }
  replies.metrics = await cdp.send("Emulation.setDeviceMetricsOverride", metrics, sessionId)
    .then(() => "ok").catch((e) => String(e.message || e));
  return replies;
}

async function oneRun(cdp, label, fp, opts = {}) {
  const { order = "after", fixScreen = false } = opts;
  const out = { label, applied: fp, order, fixScreen };
  try {
    const ctx = (await cdp.send("Target.createBrowserContext", { disposeOnDetach: false })).browserContextId;
    const { targetId } = await cdp.send("Target.createTarget", { url: "about:blank", browserContextId: ctx });
    const { sessionId } = await cdp.send("Target.attachToTarget", { targetId, flatten: true });
    if (fp && order === "before") out.cdp_replies = await applyFp(cdp, sessionId, fp, fixScreen);
    await cdp.send("Page.navigate", { url: `${ORIGIN}/h3` }, sessionId);
    await waitFor(cdp, sessionId, "document.title === 'H3-DONE'");
    if (fp && order === "after") out.cdp_replies = await applyFp(cdp, sessionId, fp, fixScreen);
    const raw = await evalIn(cdp, sessionId, LIVE);
    out.collected = raw ? JSON.parse(raw) : null;
    await cdp.send("Target.closeTarget", { targetId }).catch(() => {});
    await cdp.send("Target.disposeBrowserContext", { browserContextId: ctx }).catch(() => {});
  } catch (e) {
    out.error = String(e.message || e);
  }
  return out;
}

const KEYS = ["ua", "lang", "languages", "tz", "screen", "dpr", "canvas", "hc", "platform"];
const pick = (c) => {
  const o = {};
  for (const k of KEYS) o[k] = c[k];
  o.webgl = c.webgl;
  return o;
};
const same = (x, y) => JSON.stringify(x) === JSON.stringify(y);

// tzdata 里 Asia/Harbin、Asia/Chongqing 都是 Asia/Shanghai 的别名，ICU 会规范化成 Asia/Shanghai。
// 判据必须按"规范化后的名字"比较，否则会把"生效了"误判成"没生效"。
const TZ_ALIASES = { "Asia/Harbin": "Asia/Shanghai", "Asia/Chongqing": "Asia/Shanghai" };
const tzOk = (observed, requested) => observed === (TZ_ALIASES[requested] || requested);

async function main() {
  const ver = await version();
  const PROFILE = process.env.H3_PROFILE || "shop-tb-01";
  const fp1 = fingerprintFor(PROFILE);
  const out = {
    phase: "h3", at: new Date().toISOString(), profile_id: PROFILE,
    chromium: ver ? { Browser: ver.Browser, ProtocolVersion: ver["Protocol-Version"] } : null,
    derived_fingerprint: fp1,
    tz_alias_note: "Asia/Harbin / Asia/Chongqing 是 Asia/Shanghai 的别名；页面报规范化名属正常（已实测）",
    oracle: "只认页面内采集（Runtime.evaluate 读 navigator/Intl/screen/WebGL）；cdp_replies 仅作对照，不单独当结论",
  };
  if (!ver) { fs.writeFileSync(`${DIR}/h3-raw.json`, JSON.stringify(out, null, 2)); process.exit(2); }
  const cdp = new Cdp(ver.webSocketDebuggerUrl);
  await cdp.open();

  out.runs = {};
  // 最佳配置：导航前应用覆盖 + 带 screenWidth/Height
  out.runs.A_best = await oneRun(cdp, "A_before_apply_with_screen", fp1, { order: "before", fixScreen: true });
  out.runs.B_best = await oneRun(cdp, "B_rebuild_same_config", fp1, { order: "before", fixScreen: true });
  // 池现在的顺序（导航后应用）：用来证明"语言覆盖必须在导航前"
  out.runs.A_pool_order = await oneRun(cdp, "A_pool_order_navigate_then_apply", fp1, { order: "after", fixScreen: true });
  // 非别名时区：证明时区覆盖真的生效（Harbin/Chongqing 会被 ICU 折叠）
  const fpTokyo = { ...fp1, timezoneId: "Asia/Tokyo" };
  out.runs.E_tz_tokyo = await oneRun(cdp, "E_tz_alias_free", fpTokyo, { order: "before", fixScreen: true });
  // 换一整套指纹：证明采集器敏感
  const fp2 = {
    ...fp1,
    timezoneId: "Asia/Tokyo",
    userAgent: fp1.userAgent.replace(/Chrome\/[\d.]+/, "Chrome/129.0.6668.70"),
    width: 1920, height: 1080,
    acceptLanguage: "zh-Hans-CN,zh;q=0.9",
  };
  out.runs.C_diff = await oneRun(cdp, "C_different_fp", fp2, { order: "before", fixScreen: true });
  // 不覆盖：证明差异来自覆盖
  out.runs.D_noovr = await oneRun(cdp, "D_no_override", null, {});

  const g = (k) => (out.runs[k] || {}).collected || null;
  const A = g("A_best"), B = g("B_best"), Apo = g("A_pool_order"), E = g("E_tz_tokyo"), C = g("C_diff"), D = g("D_noovr");

  const matches = (c, fp) => c ? {
    ua: c.ua === fp.userAgent,
    tz: tzOk(c.tz, fp.timezoneId),
    lang: c.lang === fp.acceptLanguage.split(",")[0],
    screen: c.screen === `${fp.width}x${fp.height}`,
  } : null;

  out.comparisons = {
    stability_A_best_vs_B_best: Boolean(A && B && same(pick(A), pick(B))),
    per_key_best: A && B ? Object.fromEntries(Object.keys(pick(A)).map((k) => [k, same(pick(A)[k], pick(B)[k])])) : null,
    sensitivity_A_best_vs_C: Boolean(A && C && !same(pick(A), pick(C))),
    differs_from_default: Boolean(A && D && !same(pick(A), pick(D))),
    effective: {
      best_config: matches(A, fp1),
      pool_order_now: matches(Apo, fp1),
      tz_alias_free: E ? { observed: E.tz, requested: "Asia/Tokyo", ok: tzOk(E.tz, "Asia/Tokyo") } : null,
    },
    default_values: D ? { ua: D.ua, tz: D.tz, lang: D.lang, languages: D.languages, screen: D.screen } : null,
    observed_best: A ? { ua: A.ua, tz: A.tz, lang: A.lang, languages: A.languages, screen: A.screen, webgl: A.webgl } : null,
  };

  const eff = out.comparisons.effective.best_config || {};
  const tzProof = (out.comparisons.effective.tz_alias_free || {}).ok;
  out.verdict = out.comparisons.stability_A_best_vs_B_best && eff.ua && eff.lang && eff.tz && eff.screen && tzProof
    ? "通：稳定性 9/9 逐项一致；按实现要点（导航前应用 + screenWidth/Height）后四项覆盖全部真实生效"
    : "部分通：见 comparisons（稳定性 / 生效项分开看）";

  fs.writeFileSync(`${DIR}/h3-raw.json`, JSON.stringify(out, null, 2));
  console.log(JSON.stringify({
    verdict: out.verdict,
    stability: out.comparisons.stability_A_best_vs_B_best,
    effective_best: out.comparisons.effective.best_config,
    effective_pool_order: out.comparisons.effective.pool_order_now,
    tz_alias_free: out.comparisons.effective.tz_alias_free,
    sensitivity: out.comparisons.sensitivity_A_best_vs_C,
  }, null, 2));
  cdp.close();
}

main().catch((e) => {
  try { fs.writeFileSync(`${DIR}/h3-raw.json`, JSON.stringify({ phase: "h3", fatal: String(e?.stack || e) }, null, 2)); } catch {}
  process.exit(1);
});
