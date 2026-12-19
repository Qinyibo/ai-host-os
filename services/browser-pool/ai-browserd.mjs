#!/usr/bin/env node
// ai-browserd —— 共享 Chromium + CDP 多空间调度（稳定优先版）
//
// 稳定性约束（CI 断言对应）：
//   - 所有 CDP 调用硬超时（默认 30s），超时即明确失败，不无限等待
//   - 队列任务先 rename 成 .processing 再处理；崩溃重启后自动 requeue，不静默丢
//   - evict 前原子落盘 storageState（tmp+rename）；restore 可把 cookie 会话恢复
//   - 任何失败写审计 /var/lib/ai-host/audit/events.jsonl
import { spawn, spawnSync } from "node:child_process";
import net from "node:net";
import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";

const STATE = process.env.BROWSER_STATE ?? "/var/lib/ai-host/browser";
const QUEUE = path.join(STATE, "queue");
const SPACES = path.join(STATE, "spaces");
const AUDIT = process.env.BROWSER_AUDIT ?? "/var/lib/ai-host/audit/events.jsonl";
const PORT = Number(process.env.CDP_PORT ?? 9334);
const CHROME = process.env.CHROME ?? "/opt/chromium/chrome-linux/headless_shell";
const USER_DIR = process.env.CHROME_PROFILE ?? "/var/lib/ai-host/browser/profile";

// 出网兜底：宿主若跑着本地代理（fake-ip），guest 的普通 DNS 会拿到 198.18.x 假地址，
// Chromium 就会停在 chrome-error://。这里用 DoH 直接解析真实 A 记录，再用
// --host-resolver-rules 覆盖掉坏 DNS，做到"宿主代理开不开都能跑"。
const DOH_URL = process.env.DOH_URL ?? "https://1.1.1.1/dns-query";
const RESOLVER_DOMAINS = (process.env.RESOLVER_DOMAINS ??
  "excalidraw.com,example.com,www.example.com,app.diagrams.net")
  .split(",").map((s) => s.trim()).filter(Boolean);
const FAKE_IP_RE = /^198\.18\./;

async function dohResolveA(name) {
  try {
    const r = await fetch(`${DOH_URL}?name=${encodeURIComponent(name)}&type=A`, {
      headers: { accept: "application/dns-json" },
      signal: AbortSignal.timeout(5000),
    });
    const j = await r.json();
    const ips = (j.Answer ?? []).filter((a) => a.type === 1).map((a) => a.data);
    return ips.find((ip) => !FAKE_IP_RE.test(ip)) ?? null;
  } catch { return null; }
}

async function buildResolverRules() {
  const maps = [];
  await Promise.all(RESOLVER_DOMAINS.map(async (d) => {
    const ip = await dohResolveA(d);
    if (ip) maps.push(`MAP ${d} ${ip}`);
  }));
  return maps.join(",");
}
const POLL_MS = Number(process.env.POLL_MS ?? 500);
// 有 fs.watch(inotify) 时新请求会立刻唤醒；空闲兜底轮询放宽到 1s（原来 500ms 空转一次）。
const IDLE_POLL_MS = Number(process.env.IDLE_POLL_MS ?? 1000);
const CDP_TIMEOUT_MS = Number(process.env.CDP_TIMEOUT_MS ?? 30000);

for (const d of [STATE, QUEUE, SPACES, path.dirname(AUDIT)]) fs.mkdirSync(d, { recursive: true });

const log = (...a) => console.log(`[${new Date().toISOString()}]`, ...a);
function audit(action, detail = {}) {
  try {
    fs.appendFileSync(AUDIT, JSON.stringify({
      ts: Math.floor(Date.now() / 1000), actor: "ai-browserd", action, ...detail,
    }) + "\n");
  } catch { /* 审计失败不影响主流程 */ }
}

const spaces = new Map();
// new_space 幂等表：request_id -> 首次返回的 reply（上限 MEMO_MAX，超出淘汰最旧）
const REQUEST_MEMO = new Map();
// A1+A3 严格模式（默认关，不动已发布行为）：
//   A3-① 指纹在导航之前应用；A3-② setDeviceMetricsOverride 必带 screenWidth/Height；
//   A3-③ 时区表去掉 tzdata 别名；A1 驱逐时把 localStorage 导出到磁盘、恢复时回灌。
// 依据：docs/evidence/{h1-login-state,h3-fingerprint}.json + docs/specs/MULTI-ACCOUNT.md §2.1/§2.3
const STRICT_FP = process.env.AI_BROWSER_FINGERPRINT_STRICT === "1";
// 池容量与同域限流（D 阶段：LRU 自动驱逐 + 同域并发 ≤N）
const MAX_SPACES = Number(process.env.BROWSER_MAX_SPACES || 12);
const DOMAIN_MAX = Number(process.env.BROWSER_DOMAIN_MAX || 3);
const DOMAIN_TIMEOUT_MS = Number(process.env.BROWSER_DOMAIN_TIMEOUT_MS || 30000);
const QUEUE_MAX = Number(process.env.BROWSER_QUEUE_MAX || 20);
const domainQueue = [];

function hostOf(url) {
  try { return new URL(url).hostname.toLowerCase(); } catch { return ""; }
}
function countDomain(host) {
  if (!host) return 0;
  let n = 0;
  for (const s of spaces.values()) {
    if (s.state === "evicted") continue;
    if (hostOf(s.url) === host) n++;
  }
  return n;
}
function queuedFor(host) { return domainQueue.filter((q) => q.host === host).length; }

/// 同域限流：满了就排队等空位；队列满 / 等超时 → 拒绝
async function acquireDomain(host, spaceHint, opts = {}) {
  if (!host) return { queued: false };
  // 多店铺场景：同一平台域名下 12 个账号是常态，域名级并发上限会直接卡死。
  // 所以域名限流只保留给「无账号的公开抓取」；有 account_id/egress_id 的空间
  // 按空间自身节奏（SPACE_MIN_INTERVAL_MS）限流，见 paceSpace()。
  if (opts.account_id || opts.egress_id || opts.space_rate_limit === false) {
    return { queued: false, account_scoped: true };
  }
  if (countDomain(host) < DOMAIN_MAX) return { queued: false };
  if (domainQueue.length >= QUEUE_MAX) {
    audit("space.rejected", { reason: "domain_limit", domain: host, queue: "full" });
    return { rejected: true, error: "DOMAIN_QUEUE_FULL" };
  }
  const item = { host, ts: now() };
  domainQueue.push(item);
  const t0 = Date.now();
  audit("space.queued", { domain: host, position: queuedFor(host) });
  while (Date.now() - t0 < DOMAIN_TIMEOUT_MS) {
    if (countDomain(host) < DOMAIN_MAX) {
      const idx = domainQueue.indexOf(item);
      if (idx >= 0) domainQueue.splice(idx, 1);
      return { queued: true, queued_ms: Date.now() - t0 };
    }
    await new Promise((r) => setTimeout(r, 100));
  }
  const idx = domainQueue.indexOf(item);
  if (idx >= 0) domainQueue.splice(idx, 1);
  audit("space.rejected", { reason: "domain_limit", domain: host, waited_ms: Date.now() - t0 });
  return { rejected: true, error: "DOMAIN_LIMIT_TIMEOUT", waited_ms: Date.now() - t0 };
}

// 空间级节奏：每空间自己的请求间隔（默认 1 req/2s），多店铺同域互不排队
const SPACE_MIN_INTERVAL_MS = Number(process.env.SPACE_MIN_INTERVAL_MS ?? 2000);

async function paceSpace(s) {
  if (!s) return 0;
  const last = s.last_action_at ?? 0;
  const wait = SPACE_MIN_INTERVAL_MS - (Date.now() - last);
  if (wait > 0) await new Promise((r) => setTimeout(r, wait));
  s.last_action_at = Date.now();
  return Math.max(0, wait);
}

// 指纹隔离：每空间独立的 UA/语言/时区/屏幕尺寸（确定性，由 space_id 派生）。
// 不碰 canvas/WebGL——只做基础画像，12 个账号共用一份画像等于自己举报自己。
// A3-③（strict）：时区表不再用 tzdata 别名（Asia/Harbin、Asia/Chongqing 会被 ICU 规范化成
// Asia/Shanghai，等于三个空间共用两个时区且无法验证），换成可直接验证的独立时区。
const TZ_POOL = STRICT_FP
  ? ["Asia/Shanghai", "Asia/Tokyo", "Europe/Berlin"]
  : ["Asia/Shanghai", "Asia/Chongqing", "Asia/Harbin"];

function fingerprintFor(space_id) {
  const h = crypto.createHash("sha256").update(space_id).digest();
  const uaVersions = ["131.0.6778.33", "130.0.6723.58", "129.0.6668.70"];
  const langs = ["zh-CN,zh;q=0.9", "zh-CN,zh;q=0.8,en;q=0.6", "zh-Hans-CN,zh;q=0.9"];
  const tzs = TZ_POOL;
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

async function applyFingerprint(fingerprint, sessionId) {
  await send("Network.setUserAgentOverride", {
    userAgent: fingerprint.userAgent, acceptLanguage: fingerprint.acceptLanguage,
  }, sessionId).catch(() => {});
  await send("Emulation.setTimezoneOverride", { timezoneId: fingerprint.timezoneId }, sessionId).catch(() => {});
  const metrics = {
    width: fingerprint.width, height: fingerprint.height,
    deviceScaleFactor: 1, mobile: false,
  };
  // A3-②：不带 screenWidth/screenHeight 时页面 screen 仍是 800x600（只有视口变了），
  // 这会让"UA 说 1920×1080、screen 说 800×600"变成新的矛盾信号。
  if (STRICT_FP) { metrics.screenWidth = fingerprint.width; metrics.screenHeight = fingerprint.height; }
  await send("Emulation.setDeviceMetricsOverride", metrics, sessionId).catch(() => {});
}

// 内存水位阀（4GB 目标）：used > 70% 就提前驱逐最久未用的非钉住空间，
// 给 AI 让路——不要等 OOM 发生（OOM 那一刻死的是谁不由我们控制）。
const MEM_WATERMARK = Number(process.env.AI_MEM_WATERMARK ?? 0.70);

function guestUsedPct() {
  try {
    const mi = fs.readFileSync("/proc/meminfo", "utf8");
    const t = /^MemTotal:\s+(\d+)/m.exec(mi);
    const a = /^MemAvailable:\s+(\d+)/m.exec(mi);
    if (!t || !a) return 0;
    return ((Number(t[1]) - Number(a[1])) / Number(t[1])) * 100;
  } catch { return 0; }
}

async function watermarkEvict() {
  const used = guestUsedPct();
  if (used < MEM_WATERMARK * 100) return null;
  const cand = [...spaces.entries()]
    .filter(([, s]) => s.state !== "evicted" && !s.pinned)
    .sort((a, b) => (a[1].last_active_at || a[1].created_at) - (b[1].last_active_at || b[1].created_at))[0];
  if (!cand) return null;
  const [sid, s] = cand;
  await paceSpace(s);
  await exportLocalStorage(sid, s);   // A1：必须在 dispose 之前、页面还在时导出
  await saveStorageState(sid, s);
  if (s.browserContextId) {
    await send("Target.disposeBrowserContext", { browserContextId: s.browserContextId }).catch(() => {});
  }
  s.browserContextId = null; s.targetId = null; s.sessionId = null; s.state = "evicted";
  flush();
  audit("space.evicted", { space_id: sid, reason: "watermark", used_pct: Math.round(used) });
  return { space_id: sid, used_pct: used };
}

/// LRU：池满时驱逐最久未访问的非 evicted 空间
async function lruEvictIfNeeded() {
  if (spaces.size < MAX_SPACES) return null;
  const cand = [...spaces.entries()]
    .filter(([, s]) => s.state !== "evicted" && !s.pinned)
    .sort((a, b) => (a[1].last_active_at || a[1].created_at) - (b[1].last_active_at || b[1].created_at))[0];
  if (!cand) return null;
  const [sid, s] = cand;
  const idle = now() - (s.last_active_at || s.created_at);
  await exportLocalStorage(sid, s);   // A1：LRU 驱逐同样要先导出 localStorage
  await saveStorageState(sid, s);
  if (s.browserContextId) {
    await send("Target.disposeBrowserContext", { browserContextId: s.browserContextId }).catch(() => {});
  }
  s.browserContextId = null; s.targetId = null; s.sessionId = null; s.state = "evicted";
  flush();
  audit("space.evicted", { space_id: sid, reason: "lru", idle_s: idle });
  return { space_id: sid, idle_s: idle };
}

const MEMO_MAX = 200;
let seq = 0;
const pending = new Map();
let ws = null;
let child = null;

function makeId(prefix) { return prefix + crypto.randomBytes(4).toString("hex"); }
function now() { return Math.floor(Date.now() / 1000); }

function writeJsonAtomic(p, doc) {
  fs.mkdirSync(path.dirname(p), { recursive: true });
  const tmp = `${p}.tmp-${process.pid}`;
  fs.writeFileSync(tmp, JSON.stringify(doc, null, 2));
  fs.renameSync(tmp, p);
}

function send(method, params = {}, sessionId) {
  return new Promise((resolve, reject) => {
    const id = ++seq;
    const timer = setTimeout(() => {
      pending.delete(id);
      reject(new Error(`TIMEOUT ${method}`));
    }, CDP_TIMEOUT_MS);
    pending.set(id, (m) => {
      clearTimeout(timer);
      if (m.error) reject(new Error(`${method}: ${m.error.message}`));
      else resolve(m.result);
    });
    try {
      ws.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
    } catch (e) {
      clearTimeout(timer);
      pending.delete(id);
      reject(e);
    }
  });
}

// 默认 UA 带 "HeadlessChrome"，是最容易被站点判死的一处痕迹；
// 用同一 Chromium 版本号拼一个普通桌面 UA（不做任何 canvas/WebGL 伪造）。
let _ua = null;
function normalChromeUa() {
  if (_ua) return _ua;
  let ver = process.env.CHROME_UA_VERSION ?? "130.0.0.0";
  try {
    const out = spawnSync(CHROME, ["--version"], { encoding: "utf8", timeout: 5000 });
    const m = /(\d+\.\d+\.\d+\.\d+)/.exec(out.stdout || "");
    if (m) ver = m[1];
  } catch {}
  _ua = `Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/${ver} Safari/537.36`;
  return _ua;
}

async function connectCdp() {
  // 安全红线：Chromium 沙箱必须开。root 无法开沙箱（Chromium 直接拒绝启动），
  // 所以这里 fail loud —— 服务必须以 ai-shell 用户跑（ai-browserd.service User=）。
  if (typeof process.getuid === "function" && process.getuid() === 0) {
    log("拒绝以 root 运行（Chromium 沙箱必须可用；用 ai-shell 用户）");
    audit("browserd.refused", { reason: "root_without_sandbox" });
    process.exit(1);
  }
  const chromeArgs = [
    `--remote-debugging-port=${PORT}`, `--user-data-dir=${USER_DIR}`,
    "--disable-gpu", "--disable-dev-shm-usage",
    "--disable-background-networking",
    // 去自动化痕迹：navigator.webdriver=false；UA 不带 HeadlessChrome（见 normalChromeUa）
    "--disable-blink-features=AutomationControlled",
    // 后台 tab 不许节流：AI 的任务经常在不可见标签里跑
    "--disable-background-timer-throttling",
    "--disable-renderer-backgrounding",
    "--disable-backgrounding-occluded-windows",
    `--user-agent=${normalChromeUa()}`,
    "--headless",
  ];
  const resolverRules = await buildResolverRules();
  if (resolverRules) {
    chromeArgs.push(`--host-resolver-rules=${resolverRules}`);
    log("resolver rules", resolverRules);
  } else {
    log("resolver rules", "(none, 使用 guest DNS)");
  }
  chromeArgs.push("about:blank");
  child = spawn(CHROME, chromeArgs, { stdio: ["ignore", "ignore", "pipe"] });
  child.stderr.on("data", () => {});
  child.on("exit", (c, s) => { log("chromium exited", c, s); audit("chromium.exit", { code: c, signal: s }); });

  let version = null;
  for (let i = 0; i < 200; i++) {
    try { version = await (await fetch(`http://127.0.0.1:${PORT}/json/version`)).json(); break; }
    catch { await new Promise((r) => setTimeout(r, 200)); }
  }
  if (!version) throw new Error("CDP 未就绪");
  ws = new WebSocket(version.webSocketDebuggerUrl);
  await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
  ws.onmessage = (ev) => {
    const m = JSON.parse(ev.data);
    if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); }
  };
  log("chromium ready", version.Browser);
}

// ---------- 人工验证（challenge）自动检测 ----------
// v1 只做规则：AX/文本关键词 + 常见 captcha DOM 特征。
// 检测到就由浏览器任务自己向 workspaced 发 request_handoff（不是外部脚本代发）。
const CHALLENGE_TEXT = [/\u9a8c\u8bc1/, /\u4eba\u673a/, /verify you are human/i, /\u6ed1\u52a8\u9a8c\u8bc1/, /captcha/i];

function wsCall(obj, timeoutMs = 5000) {
  return new Promise((resolve) => {
    const sock = net.connect("/run/ai-host/workspaced.sock");
    let buf = "";
    const done = (v) => { try { sock.destroy(); } catch {} resolve(v); };
    const timer = setTimeout(() => done(buf), timeoutMs);
    sock.on("connect", () => sock.write(JSON.stringify(obj) + "\n"));
    sock.on("data", (d) => { buf += d; });
    sock.on("end", () => { clearTimeout(timer); done(buf); });
    sock.on("error", () => { clearTimeout(timer); done(""); });
  });
}

async function evalInSpace(s, expr) {
  let sid = s.sessionId;
  if (!sid) {
    sid = (await send("Target.attachToTarget", { targetId: s.targetId, flatten: true })).sessionId;
    s.sessionId = sid;
  }
  await send("Page.enable", {}, sid).catch(() => {});
  const r = await send("Runtime.evaluate", { expression: expr, returnByValue: true }, sid);
  return r?.result?.value ?? "";
}

async function waitReady(s, timeoutMs = 8000) {
  const t0 = Date.now();
  while (Date.now() - t0 < timeoutMs) {
    try {
      const st = await evalInSpace(s, "document.readyState");
      if (st === "complete" || st === "interactive") return true;
    } catch {}
    await new Promise((r) => setTimeout(r, 250));
  }
  return false;
}

const CHALLENGE_PROBE = `(() => {
  const t = document.body ? (document.body.innerText || "").slice(0, 4000) : "";
  const iframes = [...document.querySelectorAll("iframe")].map((f) => f.src || "").filter((u) => /recaptcha|hcaptcha|turnstile|geetest/i.test(u));
  const nodes = [...document.querySelectorAll("[id*=captcha],[class*=captcha],[id*=verify],[data-captcha],button")].slice(0, 40)
    .map((e) => ((e.id || "") + " " + (e.className || "") + " " + (e.innerText || "")).trim()).filter(Boolean);
  return JSON.stringify({ text: t, iframes, nodes });
})()`;

async function detectChallenge(space_id, s) {
  try {
    await waitReady(s);
    const raw = await evalInSpace(s, CHALLENGE_PROBE);
    if (!raw) return null;
    const doc = JSON.parse(raw);
    const evidence = [];
    let kind = null;
    for (const re of CHALLENGE_TEXT) {
      if (doc.text && re.test(doc.text)) { kind = "text"; evidence.push(`text:${re}`); break; }
    }
    for (const e of doc.nodes || []) {
      if (evidence.length) break;
      if (CHALLENGE_TEXT.some((re) => re.test(e))) { kind = "dom"; evidence.push(`dom:${e.slice(0, 80)}`); }
    }
    if (!kind && (doc.iframes || []).length) { kind = "iframe"; evidence.push(...doc.iframes.slice(0, 3)); }
    if (!kind) return null;
    const host = (() => { try { return new URL(s.url).hostname; } catch { return ""; } })();
    audit("challenge_detected", { space_id, kind, evidence: evidence.slice(0, 3), tab_origin: host });
    // 撞墙说明这个域名对当前指纹不友好：记入风险清单，下次一律 headed（事前）。
    // 绝不在被标记的空间上重试——那会把标签带到主账号；重试必须开全新 headed 空间。
    addRiskDomain(host, `challenge_detected:${kind}`);
    if (s.owner_task_id) {
      const reply = await wsCall({
        op: "task_ctl", task_id: s.owner_task_id, action: "request_handoff",
        actor: "ai", tab_origin: host, reason: "captcha",
      });
      audit("challenge.handoff_requested", { space_id, task_id: s.owner_task_id, reply: String(reply).slice(0, 200) });
    }
    return { kind, evidence };
  } catch (e) {
    audit("challenge.detect_failed", { space_id, error: e.message });
    return null;
  }
}

const MAIN_JAR = path.join(STATE, "main-profile.json");
function readMainJar() {
  try { return JSON.parse(fs.readFileSync(MAIN_JAR, "utf8")).cookies ?? []; } catch { return []; }
}
function writeMainJar(cookies) { writeJsonAtomic(MAIN_JAR, { cookies, saved_at: now() }); }
function domainMatches(cookieDomain, allowed) {
  const c = String(cookieDomain ?? "").replace(/^\./, "").toLowerCase();
  const a = String(allowed ?? "").replace(/^\./, "").toLowerCase();
  return !!c && !!a && (c === a || c.endsWith("." + a));
}
let pssCache = { at: 0, mb: 0 };
function measureChromePssMb() {
  // 慢机优化：扫整个 /proc + 每个 headless_shell 的 smaps_rollup 不便宜；
  // flush() 常被连续调用，5s 内复用上一次的测量结果。
  const t = Date.now();
  if (pssCache.at && t - pssCache.at < 5000) return pssCache.mb;
  let totKb = 0;
  try {
    for (const pid of fs.readdirSync("/proc")) {
      if (!/^\d+$/.test(pid)) continue;
      let cmd = "";
      try { cmd = fs.readFileSync(`/proc/${pid}/cmdline`, "utf8"); } catch { continue; }
      if (!cmd.includes("headless_shell")) continue;
      try {
        const roll = fs.readFileSync(`/proc/${pid}/smaps_rollup`, "utf8");
        const m = /^Pss:\s+(\d+)/m.exec(roll);
        if (m) totKb += Number(m[1]);
      } catch {}
    }
  } catch {}
  pssCache = { at: t, mb: Math.round((totKb / 1024) * 10) / 10 };
  return pssCache.mb;
}

function poolDoc() {
  const all = [...spaces.values()];
  return {
    ts: now(),
    active_spaces: all.filter((s) => s.state === "active-visible" || s.state === "warm-headless").length,
    evictable_spaces: all.filter((s) => s.state === "evicted").length,
    ram_mb: Math.round(process.memoryUsage().rss / 1048576),
    quota: { active_max: 4, evictable_max: MAX_SPACES },
    browser_mode: "headless",
    pss_mb: measureChromePssMb(),
    // 多店铺语义：限流按空间，不按域名（域名冲突只影响公开抓取）
    spaces: [...spaces.values()].map((s) => ({
      space_id: s.space_id,
      domain: hostOf(s.url),
      mode: s.mode ?? "headless",
      state: s.state,
      pinned: !!s.pinned,
      account_id: s.account_id ?? null,
      egress_id: s.egress_id ?? null,
      pace_ms: SPACE_MIN_INTERVAL_MS,
      inflight: 0,
      queued: 0,
    })),
    domains: [...new Set([...spaces.values()].map((s) => hostOf(s.url)).filter(Boolean))].map((d) => ({
      domain: d, inflight: countDomain(d), queued: queuedFor(d),
    })),
    cdn: { port: 0, endpoint: `tcp://127.0.0.1:${PORT}`, pid: process.pid },
  };
}

function flush() {
  writeJsonAtomic(path.join(STATE, "pool.json"), poolDoc());
  for (const [sid, s] of spaces) {
    writeJsonAtomic(path.join(SPACES, sid, "meta.json"), {
      space_id: sid,
      url: s.url,
      title: s.title ?? "",
      mode: s.mode ?? "headless",
      mode_reason: s.mode_reason ?? "",
      pinned: !!s.pinned,
      account_id: s.account_id ?? null,
      egress_id: s.egress_id ?? null,
      fingerprint: s.fingerprint ?? null,
      visible: s.state === "active-visible",
      owner_task_id: s.owner_task_id ?? "t01",
      lease_id: s.lease_id,
      state: s.state,
      lease_expires_at: now() + 60,
      created_at: s.created_at,
      last_active_at: now(),
    });
  }
}

async function saveStorageState(sid, s) {
  if (!s.browserContextId) return;
  try {
    const { cookies } = await send("Storage.getCookies", { browserContextId: s.browserContextId });
    writeJsonAtomic(path.join(SPACES, sid, "storageState.json"), { cookies, url: s.url, saved_at: now() });
  } catch (e) {
    audit("space.evict.state_failed", { space_id: sid, error: e.message });
  }
}

async function restoreStorageState(sid, s) {
  const p = path.join(SPACES, sid, "storageState.json");
  if (!fs.existsSync(p)) return 0;
  try {
    const doc = JSON.parse(fs.readFileSync(p, "utf8"));
    if (!doc.cookies?.length) return 0;
    await send("Storage.setCookies", { cookies: doc.cookies, browserContextId: s.browserContextId });
    return doc.cookies.length;
  } catch (e) {
    audit("space.restore.state_failed", { space_id: sid, error: e.message });
    return 0;
  }
}

// ---------- A1：localStorage 持久化（仅在 STRICT_FP 下启用）----------
// 依据 H1 实测（docs/evidence/h1-login-state.json）：
//   cookie 能保；localStorage 原生丢失，但 DOMStorage.getDOMStorageItems 导出 + 回灌可恢复；
//   sessionStorage / IndexedDB / ServiceWorker 驱逐即丢（CDP 无 IndexedDB 域），本轮不碰。
const LS_FILE = (sid) => path.join(SPACES, `${sid}.localstorage.json`);

async function waitLoad(sessionId, tries = 60) {
  // 先让导航真的开始，否则会读到上一页的 complete
  await new Promise((r) => setTimeout(r, 250));
  for (let i = 0; i < tries; i++) {
    try {
      const r = await send("Runtime.evaluate", { expression: "document.readyState", returnByValue: true }, sessionId);
      if (r?.result?.value === "complete") return true;
    } catch { /* 导航过程中 evaluate 可能失败，继续轮询 */ }
    await new Promise((r) => setTimeout(r, 100));
  }
  return false;
}

async function originOf(sessionId) {
  try {
    const r = await send("Runtime.evaluate", { expression: "location.origin", returnByValue: true }, sessionId);
    const v = r?.result?.value;
    return typeof v === "string" && v !== "null" && v !== "about:blank" ? v : null;
  } catch { return null; }
}

// 导出必须在 dispose **之前**、页面还在时做：DOMStorage 需要目标活着
async function exportLocalStorage(sid, s) {
  if (!STRICT_FP || !s.targetId) return 0;
  try {
    const { sessionId } = await send("Target.attachToTarget", { targetId: s.targetId, flatten: true });
    await send("DOMStorage.enable", {}, sessionId).catch(() => {});
    const origins = new Set(s.origins || []);
    const cur = await originOf(sessionId);
    if (cur) origins.add(cur);
    const out = {};
    for (const origin of origins) {
      try {
        const { entries } = await send("DOMStorage.getDOMStorageItems",
          { storageId: { securityOrigin: origin, isLocalStorage: true } }, sessionId);
        if (entries && entries.length) out[origin] = entries;
      } catch (e) {
        audit("space.localstorage_export_failed", { space_id: sid, origin, error: e.message });
      }
    }
    const items = Object.values(out).reduce((n, e) => n + e.length, 0);
    if (items) writeJsonAtomic(LS_FILE(sid), { space_id: sid, url: s.url ?? null, saved_at: now(), origins: out });
    audit("space.localstorage_exported", { space_id: sid, origins: Object.keys(out), items });
    return items;
  } catch (e) {
    audit("space.localstorage_export_failed", { space_id: sid, error: e.message });
    return 0;
  }
}

// 回灌：必须在 origin 的 storage area 已经存在之后（先导航 → setDOMStorageItem → reload 让页面读到）
async function restoreLocalStorage(sid, s) {
  if (!STRICT_FP || !s.sessionId) return 0;
  const p = LS_FILE(sid);
  if (!fs.existsSync(p)) return 0;
  let doc;
  try { doc = JSON.parse(fs.readFileSync(p, "utf8")); } catch { return 0; }
  const origins = Object.keys(doc.origins || {});
  if (!origins.length) return 0;
  const sessionId = s.sessionId;
  await send("DOMStorage.enable", {}, sessionId).catch(() => {});
  let items = 0;
  for (const origin of origins) {
    for (const [k, v] of doc.origins[origin]) {
      try {
        await send("DOMStorage.setDOMStorageItem",
          { storageId: { securityOrigin: origin, isLocalStorage: true }, key: k, value: v }, sessionId);
        items++;
      } catch (e) {
        audit("space.localstorage_restore_failed", { space_id: sid, origin, key: k, error: e.message });
      }
    }
  }
  if (items) {
    await send("Page.reload", {}, sessionId).catch(() => {});
    await waitLoad(sessionId);
  }
  s.origins = [...new Set([...(s.origins || []), ...origins])];
  audit("space.localstorage_restored", { space_id: sid, origins, items });
  return items;
}

// ---------- 浏览器策略（BROWSER-POLICY.md）----------
// 模式判定必须是「事前」：撞到挑战后再换有头，标签已经贴上，晚了。
// 默认 headed（安全优先）；只有明确命中「只读、无登录、单步」才降级 headless。
const RISK_FILE = process.env.BROWSER_RISK_FILE ?? path.join(STATE, "risk-domains.txt");

function readRiskDomains() {
  try {
    return new Set(fs.readFileSync(RISK_FILE, "utf8").split("\n")
      .map((l) => l.trim().toLowerCase())
      .filter((l) => l && !l.startsWith("#")));
  } catch { return new Set(); }
}

function addRiskDomain(host, reason) {
  const h = String(host || "").trim().toLowerCase();
  if (!h) return false;
  const set = readRiskDomains();
  if (set.has(h)) return false;
  set.add(h);
  fs.mkdirSync(path.dirname(RISK_FILE), { recursive: true });
  fs.writeFileSync(RISK_FILE, [...set].sort().map((d) => `${d}  # ${reason} @${new Date().toISOString()}`).join("\n") + "\n");
  audit("risk_list.added", { domain: h, reason });
  return true;
}

function decideMode(req, host) {
  const explicit = String(req.mode ?? "").toLowerCase();
  if (explicit === "headless" || explicit === "headed") {
    return { mode: explicit, reason: "explicit" };
  }
  const risk = readRiskDomains();
  if (host && risk.has(host)) return { mode: "headed", reason: "risk_list" };
  if (req.human_watching === true) return { mode: "headed", reason: "user_watching" };
  if (req.profile === "main-clone" || (Array.isArray(req.domain_allowlist) && req.domain_allowlist.length))
    return { mode: "headed", reason: "login_required" };
  if (req.readonly_batch === true && req.login_required !== true && req.multi_step !== true)
    return { mode: "headless", reason: "readonly_batch" };
  return { mode: "headed", reason: "default_headed" };
}

// ---------- 画面流 + 输入转发（v1：业务页面不出现在屏幕上）----------
// 桌面 shell 是屏幕上唯一的窗口；业务空间通过 CDP 截图帧塞进 shell 的 <canvas>，
// 用户在 canvas 上点击时按缩放比转发成该空间的 CDP 鼠标事件。全部只走 127.0.0.1。
let frameServer = null;
function startFrameServer() {
  const token = crypto.randomBytes(16).toString("hex");
  const server = http.createServer(async (req, res) => {
    const url = new URL(req.url, "http://127.0.0.1");
    if (req.headers["x-br-token"] !== token) {
      res.writeHead(401, { "content-type": "application/json" });
      res.end('{"error":"unauthorized"}');
      return;
    }
    const sid = url.searchParams.get("space") || "";
    const s = spaces.get(sid);
    if (!s || !s.sessionId) {
      res.writeHead(404, { "content-type": "application/json" });
      res.end('{"error":"NO_SPACE"}');
      return;
    }
    try {
      if (req.method === "GET" && url.pathname === "/frame") {
        const { data } = await send("Page.captureScreenshot", { format: "jpeg", quality: 60 }, s.sessionId);
        const buf = Buffer.from(data, "base64");
        s.last_action_at = s.last_action_at || 0;
        res.writeHead(200, { "content-type": "image/jpeg", "cache-control": "no-store", "content-length": buf.length });
        res.end(buf);
        return;
      }
      if (req.method === "POST" && url.pathname === "/input") {
        let body = "";
        for await (const chunk of req) body += chunk;
        const doc = JSON.parse(body || "{}");
        if (doc.type === "click") {
          const x = Number(doc.x) || 0, y = Number(doc.y) || 0;
          await paceSpace(s);
          await send("Input.dispatchMouseEvent", { type: "mousePressed", x, y, button: "left", clickCount: 1 }, s.sessionId);
          await send("Input.dispatchMouseEvent", { type: "mouseReleased", x, y, button: "left", clickCount: 1 }, s.sessionId);
          audit("space.input_forwarded", { space_id: sid, kind: "click", x, y });
        }
        res.writeHead(200, { "content-type": "application/json" });
        res.end('{"ok":true}');
        return;
      }
      res.writeHead(404); res.end("{}");
    } catch (e) {
      audit("frame.failed", { space_id: sid, error: e.message });
      res.writeHead(500, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: e.message }));
    }
  });
  server.listen(0, "127.0.0.1", () => {
    const port = server.address().port;
    fs.mkdirSync("/run/ai-host", { recursive: true });
    fs.writeFileSync("/run/ai-host/browserd.port", `${port}\n`);
    fs.writeFileSync("/run/ai-host/browserd.token", `${token}\n`);
    try { fs.chmodSync("/run/ai-host/browserd.token", 0o644); } catch {}
    log("frame server", port);
    audit("frame.server_started", { port });
  });
  frameServer = server;
}

async function handleNewSpace(req) {
  // 幂等：同一个 idempotency_key（调用方 request_id）重复投递，返回第一次的结果，不重复建空间
  const memoKey = req.idempotency_key ?? req.request_id;
  if (memoKey) {
    const memo = REQUEST_MEMO.get(memoKey);
    if (memo) return { ...memo, idempotent: true };
  }
  const url0 = req.url ?? "about:blank";
  const host = hostOf(url0);
  const gate = await acquireDomain(host, null, req);
  if (gate.rejected) {
    return { ok: false, queued: false, error: gate.error, domain: host, waited_ms: gate.waited_ms ?? 0 };
  }
  const lru = await lruEvictIfNeeded();

  const space_id = makeId("sp_");
  const lease_id = makeId("lease_");
  const url = req.url ?? "about:blank";
  const decided = decideMode(req, host);
  audit("space.mode_selected", {
    space_id, url, mode: decided.mode, mode_reason: decided.reason, domain: host || null,
    task_id: req.owner_task_id ?? null,
  });
  const spaceFp = fingerprintFor(space_id);
  const { browserContextId } = await send("Target.createBrowserContext", { disposeOnDetach: false });
  const { targetId } = await send("Target.createTarget", { url: "about:blank", browserContextId });

  // A3-①（strict）：指纹必须在导航之前应用。H3 实测：导航后才应用时 navigator.language 不生效
  // （UA 会生效，所以只看 UA 会把"没生效"误判成"已生效"）。
  let challenge = null;
  let navSessionId = null;
  if (STRICT_FP) {
    try {
      navSessionId = (await send("Target.attachToTarget", { targetId, flatten: true })).sessionId;
      await applyFingerprint(spaceFp, navSessionId);
    } catch (e) {
      audit("space.fingerprint_preapply_failed", { space_id, error: e.message });
    }
  }
  // 登录态最小投影：profile=main-clone 时只注入白名单域名的 cookie（RFC §5.1/§10.1）
  let injected = 0;
  if (req.profile === "main-clone") {
    const allow = Array.isArray(req.domain_allowlist) ? req.domain_allowlist : [];
    if (allow.length) {
      const jar = readMainJar();
      const picked = jar.filter((c) => allow.some((d) => domainMatches(c.domain, d)));
      if (picked.length) {
        try {
          await send("Storage.setCookies", { cookies: picked, browserContextId });
          injected = picked.length;
        } catch (e) { audit("space.clone_failed", { space_id, error: e.message }); }
      }
    }
  }

  if (url && url !== "about:blank") {
    try {
      if (!navSessionId) navSessionId = (await send("Target.attachToTarget", { targetId, flatten: true })).sessionId;
      await send("Page.navigate", { url }, navSessionId);
    } catch (e) {
      audit("space.navigate_failed", { space_id, url, error: e.message });
    }
  }
  spaces.set(space_id, {
    space_id,
    lease_id, browserContextId, targetId, url,
    state: req.mode === "visible" ? "active-visible" : "warm-headless",
    owner_task_id: req.owner_task_id, created_at: now(), last_active_at: now(), title: "",
    profile: req.profile ?? "isolated", domain_allowlist: req.domain_allowlist ?? [], cloned_cookies: injected,
    mode: decided.mode, mode_reason: decided.reason,
    pinned: req.pin === true,
    account_id: req.account_id ?? null,
    egress_id: req.egress_id ?? null,
    fingerprint: spaceFp,
    origins: [],
    last_action_at: 0,
  });
  flush();
  audit("space.created", { space_id, url, mode: decided.mode, mode_reason: decided.reason, profile: req.profile ?? "isolated", cloned: injected });
  if (url && url !== "about:blank") {
    const s2 = spaces.get(space_id);
    if (s2 && !s2.sessionId && navSessionId) s2.sessionId = navSessionId;
    // 非 strict 保持已发布行为（导航后再应用）；strict 已在导航前应用过，不再重复
    if (!STRICT_FP && s2 && s2.fingerprint && navSessionId) await applyFingerprint(s2.fingerprint, navSessionId);
    if (s2 && navSessionId) {
      const origin = await originOf(navSessionId);
      if (origin) s2.origins = [...new Set([...(s2.origins || []), origin])];
    }
    challenge = await detectChallenge(space_id, s2);
  }
  const reply = {
    ok: true, space_id, lease_id, mode: decided.mode, mode_reason: decided.reason,
    created_at: now(), lease_expires_at: now() + 60,
    state: spaces.get(space_id).state,
    profile: req.profile ?? "isolated",
    cloned_cookies: injected,
    queued: !!gate.queued,
    queued_ms: gate.queued_ms ?? 0,
    domain: host || null,
    lru_evicted: lru ? lru.space_id : null,
    challenge: challenge ? challenge.kind : null,
  };
  if (memoKey) {
    REQUEST_MEMO.set(memoKey, reply);
    if (REQUEST_MEMO.size > MEMO_MAX) REQUEST_MEMO.delete(REQUEST_MEMO.keys().next().value);
  }
  return reply;
}

async function handleCtl(space_id, cmd) {
  if (cmd.op === "seed_main_cookie") {
    const jar = readMainJar();
    const cookie = {
      name: cmd.name ?? "main_session",
      value: cmd.value ?? "1",
      domain: cmd.domain ?? "example.com",
      path: "/",
    };
    const idx = jar.findIndex((c) => c.name === cookie.name && c.domain === cookie.domain);
    if (idx >= 0) jar[idx] = cookie; else jar.push(cookie);
    writeMainJar(jar);
    audit("profile.cookie_seeded", { domain: cookie.domain, name: cookie.name });
    return { ok: true, jar_size: jar.length, domain: cookie.domain };
  }
  const s = spaces.get(space_id);
  if (!s) return { ok: false, error: "SPACE_NOT_FOUND" };
  s.last_active_at = now();
  switch (cmd.op) {
    case "seed_main_cookie": {
      const jar = readMainJar();
      const cookie = {
        name: cmd.name ?? "main_session",
        value: cmd.value ?? "1",
        domain: cmd.domain ?? "example.com",
        path: "/",
      };
      const idx = jar.findIndex((c) => c.name === cookie.name && c.domain === cookie.domain);
      if (idx >= 0) jar[idx] = cookie; else jar.push(cookie);
      writeMainJar(jar);
      audit("profile.cookie_seeded", { domain: cookie.domain, name: cookie.name });
      return { ok: true, jar_size: jar.length, domain: cookie.domain };
    }
    case "snapshot": {
      if (!s.browserContextId || !s.targetId) return { ok: false, error: "EVICTED" };
      try {
        let sid = s.sessionId;
        if (!sid) {
          sid = (await send("Target.attachToTarget", { targetId: s.targetId, flatten: true })).sessionId;
          s.sessionId = sid;
        }
        await send("Page.enable", {}, sid);
        const expr = `(() => {
          const sel = 'a,button,input,textarea,select,[role="button"],[role="link"],[role="tab"],[role="menuitem"]';
          const els = [...document.querySelectorAll(sel)].filter((e) => {
            const r = e.getBoundingClientRect(); const st = getComputedStyle(e);
            return r.width > 0 && r.height > 0 && st.visibility !== 'hidden' && st.display !== 'none';
          }).slice(0, 200);
          const nodes = els.map((e, i) => ({
            ref: 'e' + (i + 1),
            role: (e.getAttribute('role') || e.tagName.toLowerCase()).toLowerCase(),
            name: (e.innerText || e.value || e.getAttribute('aria-label') || e.getAttribute('placeholder') || '').trim().replace(/\\s+/g, ' ').slice(0, 80),
            value: (e.value || '').slice(0, 80),
          }));
          return JSON.stringify({ url: location.href, title: document.title.slice(0, 120), nodes });
        })()`;
        const r = await send("Runtime.evaluate", { expression: expr, returnByValue: true }, sid);
        const doc = JSON.parse(r.result.value || "{}");
        const lines = [
          `# snapshot space=${space_id} url=${doc.url} title="${String(doc.title).replace(/"/g, "'")}" nodes=${doc.nodes.length} tokens=${Math.ceil(JSON.stringify(doc.nodes).length / 4)} truncated=false`,
        ];
        for (const n of doc.nodes) {
          const val = n.value ? ` value="${n.value.replace(/"/g, "'")}"` : "";
          lines.push(`${n.ref} ${n.role} "${n.name.replace(/"/g, "'")}"${val}`);
        }
        const text = lines.join("\n") + "\n";
        writeJsonAtomic(path.join(SPACES, space_id, "snapshot.json"), { text, ts: now() });
        fs.writeFileSync(path.join(SPACES, space_id, "snapshot"), text);
        audit("space.snapshot", { space_id, nodes: doc.nodes.length });
        return { ok: true, space_id, nodes: doc.nodes.length, tokens: Math.ceil(text.length / 4), url: doc.url };
      } catch (e) { return { ok: false, error: e.message }; }
    }
    case "seed_cookie": {
      if (!s.browserContextId) return { ok: false, error: "NO_CONTEXT" };
      const cookie = { name: cmd.name ?? "aihost", value: cmd.value ?? "1", domain: "example.com", path: "/" };
      try {
        await send("Storage.setCookies", { cookies: [cookie], browserContextId: s.browserContextId });
        return { ok: true, space_id, seeded: cookie.name };
      } catch (e) { return { ok: false, error: e.message }; }
    }
    case "cookies": {
      if (!s.browserContextId) return { ok: false, error: "EVICTED", cookies: [] };
      try {
        const { cookies } = await send("Storage.getCookies", { browserContextId: s.browserContextId });
        return { ok: true, space_id, cookies: cookies.map((c) => ({ name: c.name, value: c.value })) };
      } catch (e) { return { ok: false, error: e.message, cookies: [] }; }
    }
    case "pin": s.pinned = true; flush(); audit("space.pinned", { space_id }); return { ok: true, space_id, pinned: true };
    case "unpin": s.pinned = false; flush(); audit("space.unpinned", { space_id }); return { ok: true, space_id, pinned: false };
    case "evict": {
      if (s.pinned && !(cmd.force === true)) {
        audit("space.denied", { space_id, reason: "pinned" });
        return { ok: false, space_id, error: "PINNED", hint: "钉住的空间不会被 LRU 驱逐；要驱逐先 unpin 或 force" };
      }
      await paceSpace(s);
      await exportLocalStorage(space_id, s);   // A1：dispose 之前导出
      await saveStorageState(space_id, s);
      if (s.browserContextId) {
        await send("Target.disposeBrowserContext", { browserContextId: s.browserContextId }).catch(() => {});
      }
      s.browserContextId = null; s.targetId = null; s.state = "evicted";
      flush();
      audit("space.evicted", { space_id });
      return { ok: true, space_id, state: "evicted" };
    }
    case "restore": {
      if (s.state !== "evicted") return { ok: true, space_id, state: s.state, restored: 0 };
      const { browserContextId } = await send("Target.createBrowserContext", { disposeOnDetach: false });
      s.browserContextId = browserContextId;
      const restored = await restoreStorageState(space_id, s);
      const { targetId } = await send("Target.createTarget", { url: "about:blank", browserContextId });
      s.targetId = targetId;
      s.state = "warm-headless";
      let lsRestored = 0;
      if (STRICT_FP) {
        // 恢复要能验证 localStorage，就必须先把页面开回原 URL（否则没有该 origin 的 storage area）
        let back = s.url;
        try { back = JSON.parse(fs.readFileSync(LS_FILE(space_id), "utf8")).url || back; } catch { /* 没有导出文件 */ }
        // 恢复是新建了一个 context/target，指纹必须重新应用（否则页面回到 en-US@posix / UTC / 800x600）
        s.sessionId = (await send("Target.attachToTarget", { targetId, flatten: true })).sessionId;
        if (s.fingerprint) await applyFingerprint(s.fingerprint, s.sessionId);
        if (back && back !== "about:blank") {
          await send("Page.navigate", { url: back }, s.sessionId).catch(() => {});
          await waitLoad(s.sessionId);
        }
        lsRestored = await restoreLocalStorage(space_id, s);
      }
      flush();
      audit("space.restored", { space_id, cookies: restored, localstorage: lsRestored });
      return { ok: true, space_id, state: "warm-headless", restored, localstorage: lsRestored };
    }
    case "close": {
      if (s.browserContextId) {
        await send("Target.disposeBrowserContext", { browserContextId: s.browserContextId }).catch(() => {});
      }
      spaces.delete(space_id);
      flush();
      audit("space.closed", { space_id });
      return { ok: true, space_id, state: "closed" };
    }
    case "hide": s.state = "warm-headless"; flush(); return { ok: true, space_id, state: s.state };
    case "show": s.state = "active-visible"; flush(); return { ok: true, space_id, state: s.state };
    default: return { ok: false, error: "UNKNOWN_OP" };
  }
}

function requeueStale() {
  // 上次崩溃时正在处理的任务：改回 .json，保证不静默丢
  for (const f of fs.readdirSync(QUEUE)) {
    if (!f.endsWith(".processing")) continue;
    const src = path.join(QUEUE, f);
    const dst = path.join(QUEUE, f.replace(/\.processing$/, ""));
    try { fs.renameSync(src, dst); audit("queue.requeued", { file: f }); }
    catch { /* ignore */ }
  }
}

let lastWatermarkCheck = 0;
// 慢机优化：空闲时不再每 500ms 醒一次扫队列目录。有 fs.watch(inotify) 时新请求立刻唤醒
// （延迟更低，空闲唤醒更少）；watch 不可用退回 POLL_MS 轮询。
let wakeLoop = null;
let dirWatcher = null;
function setupQueueWatch() {
  try {
    dirWatcher = fs.watch(QUEUE, () => {
      if (wakeLoop) { const w = wakeLoop; wakeLoop = null; w(); }
    });
    dirWatcher.on("error", () => { try { dirWatcher.close(); } catch {} dirWatcher = null; });
  } catch { dirWatcher = null; }
}
function waitForWork() {
  const ms = dirWatcher ? IDLE_POLL_MS : POLL_MS;
  return new Promise((resolve) => {
    let done = false;
    const finish = () => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      if (wakeLoop === finish) wakeLoop = null;
      resolve();
    };
    const timer = setTimeout(finish, ms);
    wakeLoop = finish;
  });
}

async function loop() {
  fs.mkdirSync(path.join(QUEUE, "replies"), { recursive: true });
  setupQueueWatch();
  for (;;) {
    const files = fs.readdirSync(QUEUE).filter((f) => f.endsWith(".json"));
    for (const name of files) {
      const p = path.join(QUEUE, name);
      const proc = p + ".processing";
      try { fs.renameSync(p, proc); } catch { continue; }  // 已被别的实例拿走
      let req;
      try { req = JSON.parse(fs.readFileSync(proc, "utf8")); }
      catch { fs.unlinkSync(proc); continue; }
      const rid = req.request_id ?? makeId("req_");
      // 并发处理：同域排队中的 new_space 会等名额，如果把 evict 排在它后面就会被饿死
      void (async () => {
        try {
          let reply;
          if (req.kind === "new_space") reply = await handleNewSpace({ ...req, request_id: rid });
          else if (req.kind === "ctl") reply = await handleCtl(req.space_id, req);
          else reply = { ok: false, error: "UNKNOWN_KIND" };
          // 回执带 nonce：调用方据此确认"这条回执是我的"，避免读到上一轮的旧回执
          if (req._nonce) reply._nonce = req._nonce;
          writeJsonAtomic(path.join(QUEUE, "replies", `${rid}.json`), reply);
        } catch (e) {
          log("request failed", e.message);
          audit("request.failed", { kind: req.kind, space_id: req.space_id, error: e.message });
          writeJsonAtomic(path.join(QUEUE, "replies", `${rid}.json`), { ok: false, error: e.message });
        }
        try { fs.unlinkSync(proc); } catch { /* ignore */ }
      })();
    }
    if (Date.now() - lastWatermarkCheck > 10000) {
      lastWatermarkCheck = Date.now();
      try { await watermarkEvict(); } catch (e) { audit("watermark.failed", { error: e.message }); }
    }
    // 这一轮有活就立刻再扫（不留 500ms 空档）；空闲才等事件唤醒 / 兜底计时
    if (files.length === 0) await waitForWork();
  }
}

requeueStale();
await connectCdp();
startFrameServer();
flush();
await loop();
