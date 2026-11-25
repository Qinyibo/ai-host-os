#!/usr/bin/env node
// 浏览器内存账 spike v2：三层取样（公开重型 A / 公开重型 B / 本地合成压力页），每层 20 个 context。
// 记账口径：Chromium 进程 PSS 之和（RSS 不用，共享页会骗人）+ 系统 used。
import { spawn } from "node:child_process";
import http from "node:http";
import { writeFileSync, mkdirSync, readFileSync, readdirSync } from "node:fs";
import { setTimeout as sleep } from "node:timers/promises";
import zlib from "node:zlib";

const N = Number(process.env.N ?? 20);
const PORT = Number(process.env.CDP_PORT ?? 9333);
const HTTP_PORT = Number(process.env.HTTP_PORT ?? 8099);
const OUT = process.env.OUT ?? "/var/lib/ai-host/browser-spike/result.json";
const CHROME = process.env.CHROME ?? "/opt/chromium/chrome-linux/headless_shell";
const USER_DIR = "/tmp/browser-spike-profile";
const SETTLE = Number(process.env.SETTLE_MS ?? 18000);
const SYNTH_PAGE = "/usr/local/lib/ai-host/browser-spike/pressure.html";

const SAMPLES = [
  { id: "excalidraw", url: "https://excalidraw.com", kind: "public" },
  { id: "diagrams", url: "https://app.diagrams.net", kind: "public" },
  { id: "synth", url: `http://127.0.0.1:${HTTP_PORT}/pressure.html`, kind: "synthetic" },
];

mkdirSync(OUT.replace(/\/[^/]+$/, ""), { recursive: true });
const log = (...a) => console.error("[spike]", ...a);

function meminfo() {
  const text = readFileSync("/proc/meminfo", "utf8");
  const get = (k) => Number(new RegExp(`^${k}:\\s+(\\d+)`, "m").exec(text)?.[1] ?? 0) / 1024;
  const total = get("MemTotal"), available = get("MemAvailable");
  return { total, used: Math.round(total - available) };
}

/** 所有 headless_shell 进程的 PSS 之和（MB）——共享页按比例只算一次 */
function chromePssMb() {
  let sum = 0;
  for (const pid of readdirSync("/proc").filter((d) => /^\d+$/.test(d))) {
    try {
      const cmd = readFileSync(`/proc/${pid}/cmdline`, "utf8");
      if (!cmd.includes("headless_shell")) continue;
      const rollup = readFileSync(`/proc/${pid}/smaps_rollup`, "utf8");
      const m = /^Pss:\s+(\d+) kB/m.exec(rollup);
      if (m) sum += Number(m[1]) / 1024;
    } catch { /* ignore */ }
  }
  return Math.round(sum);
}

function chromeRssMb() {
  let sum = 0;
  for (const pid of readdirSync("/proc").filter((d) => /^\d+$/.test(d))) {
    try {
      const cmd = readFileSync(`/proc/${pid}/cmdline`, "utf8");
      if (!cmd.includes("headless_shell")) continue;
      const st = readFileSync(`/proc/${pid}/status`, "utf8");
      const m = /^VmRSS:\s+(\d+) kB/m.exec(st);
      if (m) sum += Number(m[1]) / 1024;
    } catch { /* ignore */ }
  }
  return Math.round(sum);
}

function serveSynth() {
  const body = readFileSync(SYNTH_PAGE);

  const makePng = (size) => {
    // 生成 size×size 的随机噪点 PNG（压缩率极低，单张 ≥1MB）
    const w = size, h = size;
    const raw = Buffer.alloc((w * 3 + 1) * h);
    for (let y = 0; y < h; y++) {
      raw[y * (w * 3 + 1)] = 0;
      for (let x = 0; x < w * 3; x++) raw[y * (w * 3 + 1) + 1 + x] = Math.floor(Math.random() * 256);
    }
    const idat = zlib.deflateSync(raw, { level: 1 });
    const chunk = (type, data) => {
      const len = Buffer.alloc(4); len.writeUInt32BE(data.length);
      const t = Buffer.from(type, "ascii");
      const crcBuf = Buffer.concat([t, data]);
      const crc = Buffer.alloc(4); crc.writeUInt32BE(crc32(crcBuf) >>> 0);
      return Buffer.concat([len, t, data, crc]);
    };
    const ihdr = Buffer.alloc(13);
    ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4);
    ihdr[8] = 8; ihdr[9] = 2; ihdr[10] = 0; ihdr[11] = 0; ihdr[12] = 0;
    return Buffer.concat([
      Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
      chunk("IHDR", ihdr), chunk("IDAT", idat), chunk("IEND", Buffer.alloc(0)),
    ]);
  };
  const crcTable = (() => {
    const t = new Int32Array(256);
    for (let n = 0; n < 256; n++) {
      let c = n;
      for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
      t[n] = c;
    }
    return t;
  })();
  function crc32(buf) {
    let c = 0xffffffff;
    for (const b of buf) c = crcTable[(c ^ b) & 0xff] ^ (c >>> 8);
    return (c ^ 0xffffffff) >>> 0;
  }
  const imgs = Array.from({ length: 20 }, (_, i) => makePng(700 + i)); // 每张 ~1-2MB
  const jsBundles = Array.from({ length: 3 }, (_, i) =>
    Buffer.from(`window.__bundle${i} = "${"x".repeat(400 * 1024)}";`));
  const bigJson = Buffer.from(JSON.stringify({
    rows: Array.from({ length: 20000 }, (_, i) => ({ id: i, v: "y".repeat(80) })),
  }));
  const font = readFileSync("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", { encoding: null });

  const server = http.createServer((req, res) => {
    const url = req.url ?? "/";
    if (url.startsWith("/pressure.html")) {
      res.writeHead(200, { "content-type": "text/html; charset=utf-8" }); res.end(body); return;
    }
    const mi = /^\/img\/(\d+)\.png$/.exec(url);
    if (mi) { res.writeHead(200, { "content-type": "image/png" }); res.end(imgs[Number(mi[1]) % imgs.length]); return; }
    const mj = /^\/js\/(\d+)\.js$/.exec(url);
    if (mj) { res.writeHead(200, { "content-type": "application/javascript" }); res.end(jsBundles[Number(mj[1]) % jsBundles.length]); return; }
    if (url.startsWith("/font.ttf")) { res.writeHead(200, { "content-type": "font/ttf" }); res.end(font); return; }
    if (url.startsWith("/big.json")) { res.writeHead(200, { "content-type": "application/json" }); res.end(bigJson); return; }
    res.writeHead(404).end("nf");
  });
  return new Promise((r) => server.listen(HTTP_PORT, "127.0.0.1", () => r(server)));
}



async function main() {
  await serveSynth();
  const spikeArgs = [
    `--remote-debugging-port=${PORT}`, `--user-data-dir=${USER_DIR}`,
    "--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage",
    "--disable-background-networking", "--headless",
  ];
  // 与 ai-browserd 一致：宿主 DNS 被本地代理 fake-ip 污染时，用 DoH 解析真实 IP 并覆盖
  try {
    const DOH = process.env.DOH_URL ?? "https://1.1.1.1/dns-query";
    const domains = (process.env.RESOLVER_DOMAINS ?? "excalidraw.com,example.com,app.diagrams.net,www.example.com")
      .split(",").map((s) => s.trim()).filter(Boolean);
    const maps = [];
    await Promise.all(domains.map(async (d) => {
      try {
        const r = await fetch(`${DOH}?name=${encodeURIComponent(d)}&type=A`, {
          headers: { accept: "application/dns-json" }, signal: AbortSignal.timeout(5000),
        });
        const j = await r.json();
        const ip = (j.Answer ?? []).filter((a) => a.type === 1).map((a) => a.data).find((x) => !/^198\.18\./.test(x));
        if (ip) maps.push(`MAP ${d} ${ip}`);
      } catch { /* ignore */ }
    }));
    if (maps.length) spikeArgs.push(`--host-resolver-rules=${maps.join(",")}`);
  } catch { /* ignore */ }
  spikeArgs.push("about:blank");
  const child = spawn(CHROME, spikeArgs, { stdio: ["ignore", "ignore", "pipe"] });
  const childErr = [];
  child.stderr.on("data", (d) => { childErr.push(d.toString()); if (childErr.length > 40) childErr.shift(); });

  let version = null;
  for (let i = 0; i < 150; i++) {
    try { version = await (await fetch(`http://127.0.0.1:${PORT}/json/version`)).json(); break; }
    catch { await sleep(200); }
  }
  if (!version) throw new Error("CDP 未就绪: " + childErr.slice(-3).join(""));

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

  const base = meminfo();
  const basePss = chromePssMb();
  const results = [];

  for (const sample of SAMPLES) {
    log("sample", sample.id, sample.url);
    const ctxs = [];
    const created = [];
    for (let i = 1; i <= N; i++) {
      const { browserContextId } = await send("Target.createBrowserContext", { disposeOnDetach: false });
      const { targetId } = await send("Target.createTarget", { url: sample.url, browserContextId });
      ctxs.push(browserContextId); created.push({ i, targetId, browserContextId });
    }
    await sleep(SETTLE);

    const probe = [];
    for (const c of created.slice(0, 3)) {
      try {
        const { sessionId } = await send("Target.attachToTarget", { targetId: c.targetId, flatten: true });
        const r = await send("Runtime.evaluate", {
          expression: "JSON.stringify({title:document.title,nodes:document.querySelectorAll('*').length,resources:performance.getEntriesByType('resource').length,transfer:performance.getEntriesByType('resource').reduce((s,e)=>s+(e.transferSize||0),0),imgs:document.images.length,url:location.href})",
          returnByValue: true,
        }, sessionId);
        probe.push(JSON.parse(r.result.value || "{}"));
        c.sessionId = sessionId;
      } catch (e) { probe.push({ error: e.message }); }
    }
    const afterLoad = meminfo();
    const pssLoad = chromePssMb();
    const rssLoad = chromeRssMb();

    const valid = probe.length > 0 && probe.every((p) => {
      const httpOk = /^https?:/.test(p.url ?? "");
      const resOk = Number(p.resources) > 0;
      if (sample.kind === "synthetic") return httpOk && Number(p.resources) >= 20 && Number(p.transfer) >= 20 * 1024 * 1024;
      return httpOk && resOk;
    });

    // 驱逐
    for (const id of ctxs) await send("Target.disposeBrowserContext", { browserContextId: id }).catch(() => {});
    await sleep(5000);
    const evicted = meminfo();
    const pssEvicted = chromePssMb();

    // 重建一个
    const t1 = Date.now();
    const { browserContextId: rb } = await send("Target.createBrowserContext", { disposeOnDetach: false });
    await send("Target.createTarget", { url: sample.url, browserContextId: rb });
    await sleep(3000);
    const rebuild_ms = Date.now() - t1;
    await send("Target.disposeBrowserContext", { browserContextId: rb }).catch(() => {});
    await sleep(2500);

    results.push({
      id: sample.id,
      kind: sample.kind,
      url: sample.url,
      valid,
      pages: probe,
      used_after_load: afterLoad.used,
      delta_used_mb: afterLoad.used - base.used,
      pss_after_load_mb: pssLoad - basePss,
      rss_after_load_mb: rssLoad,
      per_context_mb: Math.round(((pssLoad - basePss) / N) * 10) / 10,
      evict_freed_mb: afterLoad.used - evicted.used,
      pss_after_evict_mb: pssEvicted - basePss,
      rebuild_ms,
    });
    log("done", sample.id, "per_ctx", results.at(-1).per_context_mb, "valid", valid);
  }

  const out = {
    contexts: N,
    settle_ms: SETTLE,
    baseline_used_mb: base.used,
    samples: results,
    valid: results.every((r) => r.valid),
    per_context_range_mb: [
      Math.min(...results.map((r) => r.per_context_mb)),
      Math.max(...results.map((r) => r.per_context_mb)),
    ],
  };
  writeFileSync(OUT, JSON.stringify(out, null, 2));
  console.log(JSON.stringify(out));
  try { child.kill("SIGKILL"); } catch {}
  process.exit(out.valid ? 0 : 1);
}

main().catch((e) => { console.error("SPIKE_ERROR", e.message); process.exit(1); });
