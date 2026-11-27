// H2 spike：Target.createBrowserContext({proxyServer}) 是否被接受、是否真生效、是否 fail-closed。
//
// 阶段（由宿主按顺序编排，CDP_PORT 由环境变量指定）：
//   phase1       ← 实例 P（无全局代理，:9333）
//                  建 context（带 proxyServer）+ 对照 context → A/B 交叉验证
//   probe-global ← 实例 G（--proxy-server=socks5://…，:9335）
//                  默认 context 打开 h2-probe-g.test → 必须 PROXIED-OK
//                  （这一步是「探针自证」：证明记账代理与固定内容源本身是通的，
//                   否则 per-context 的负结果不能采信）
//   （宿主杀代理）
//   phase2-g     ← 实例 G：example.com 必须失败（进程级代理是否 fail-closed）
//   phase2-p     ← 实例 P：对照 context 打开 example.com 必须成功（证明网络本身没问题）
import fs from "node:fs";

const CDP_PORT = Number(process.env.CDP_PORT || 9333);
const PROXY = process.env.PROXY_URL || "socks5://127.0.0.1:18080";
const DIR = process.env.H2_DIR || "/tmp/h2";
const PHASE = process.argv[2] || "phase1";
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

class Cdp {
  constructor(url) {
    this.url = url;
    this.id = 0;
    this.pending = new Map();
  }
  async open() {
    this.ws = new WebSocket(this.url);
    await new Promise((res, rej) => {
      this.ws.onopen = res;
      this.ws.onerror = () => rej(new Error("CDP WebSocket 连接失败"));
    });
    this.ws.onmessage = (ev) => {
      const m = JSON.parse(ev.data);
      if (!m.id) return;
      const p = this.pending.get(m.id);
      if (!p) return;
      this.pending.delete(m.id);
      if (m.error) p.rej(new Error(JSON.stringify(m.error)));
      else p.res(m.result);
    };
  }
  send(method, params = {}, sessionId) {
    const id = ++this.id;
    const msg = { id, method, params };
    if (sessionId) msg.sessionId = sessionId;
    this.ws.send(JSON.stringify(msg));
    return new Promise((res, rej) => this.pending.set(id, { res, rej }));
  }
  close() {
    try { this.ws.close(); } catch {}
  }
}

async function getVersion(port) {
  for (let i = 0; i < 150; i++) {
    try {
      return await (await fetch(`http://127.0.0.1:${port}/json/version`)).json();
    } catch { await sleep(200); }
  }
  return null;
}

// 在指定 context（undefined = 实例默认 context）里开 target 并导航
async function navigate(cdp, browserContextId, url) {
  const step = { url, browserContextId: browserContextId || null };
  let targetId = null;
  try {
    const params = { url: "about:blank" };
    if (browserContextId) params.browserContextId = browserContextId;
    ({ targetId } = await cdp.send("Target.createTarget", params));
    const { sessionId } = await cdp.send("Target.attachToTarget", { targetId, flatten: true });
    try {
      const nav = await cdp.send("Page.navigate", { url }, sessionId);
      step.errorText = nav && nav.errorText ? nav.errorText : null;
    } catch (e) {
      step.navigateThrew = String(e.message || e);
    }
    let page = { title: "", body: "", href: "", ready: "" };
    for (let i = 0; i < 40; i++) {
      await sleep(250);
      try {
        const ev = await cdp.send("Runtime.evaluate", {
          expression:
            "JSON.stringify({t:document.title||'',b:(document.body&&document.body.innerText||'').slice(0,120),u:location.href,r:document.readyState})",
          returnByValue: true,
        }, sessionId);
        if (ev && ev.result && typeof ev.result.value === "string") {
          const raw = JSON.parse(ev.result.value);
          // 注意：页面里采的是 t/b/u/r 短键，这里必须映射成 title/body/href/ready，
          // 否则判据会拿 undefined 去匹配（H2 第一版就是栽在这，白报了一次"不通"）。
          page = { title: raw.t ?? "", body: raw.b ?? "", href: raw.u ?? "", ready: raw.r ?? "" };
        }
      } catch {}
      if (page.ready === "complete" && (page.title || page.body)) break;
      if (step.errorText && i >= 4) break;
    }
    step.page = page;
    step.loaded = Boolean((page.body && page.body.length) || (page.title && page.title !== "about:blank"));
    step.proxied_ok = /PROXIED-OK/.test(`${page.title} ${page.body}`);
    step.example_ok = /Example Domain/i.test(`${page.title} ${page.body}`);
  } catch (e) {
    step.error = String(e.message || e);
  } finally {
    if (targetId) { try { await cdp.send("Target.closeTarget", { targetId }); } catch {} }
  }
  return step;
}

function writeJson(name, obj) {
  fs.writeFileSync(`${DIR}/${name}`, JSON.stringify(obj, null, 2));
  console.log(JSON.stringify(obj, null, 2));
}

async function main() {
  const ver = await getVersion(CDP_PORT);
  if (!ver) {
    writeJson(`${PHASE}.json`, { phase: PHASE, port: CDP_PORT, fatal: "CDP 未就绪" });
    process.exit(2);
  }
  const chromium = {
    Browser: ver.Browser,
    ProtocolVersion: ver["Protocol-Version"],
    userAgent: ver["User-Agent"] || null,
  };
  const cdp = new Cdp(ver.webSocketDebuggerUrl);
  await cdp.open();

  if (PHASE === "phase1") {
    const out = { phase: PHASE, at: new Date().toISOString(), chromium, proxy_url: PROXY, steps: {} };
    try {
      const r = await cdp.send("Target.createBrowserContext", { proxyServer: PROXY, disposeOnDetach: false });
      out.supported = true;
      out.proxiedContextId = r.browserContextId;
      out.steps.create_with_proxy = { ok: true, browserContextId: r.browserContextId };
    } catch (e) {
      out.supported = false;
      out.steps.create_with_proxy = { ok: false, error: String(e.message || e) };
    }
    try {
      const r = await cdp.send("Target.createBrowserContext", { disposeOnDetach: false });
      out.controlContextId = r.browserContextId;
      out.steps.create_control = { ok: true, browserContextId: r.browserContextId };
    } catch (e) {
      out.steps.create_control = { ok: false, error: String(e.message || e) };
    }
    if (out.proxiedContextId) {
      out.steps.load_a_proxied = await navigate(cdp, out.proxiedContextId, "http://h2-probe-a.test/");
    }
    if (out.controlContextId) {
      out.steps.load_b_control = await navigate(cdp, out.controlContextId, "http://h2-probe-b.test/");
    }
    const a = out.steps.load_a_proxied || {};
    const b = out.steps.load_b_control || {};
    out.crosscheck = {
      a_proxied_ok: Boolean(a.proxied_ok),
      b_proxied_ok: Boolean(b.proxied_ok),
      a_error: a.errorText || a.error || null,
      b_error: b.errorText || b.error || null,
    };
    out.routing_proven = Boolean(out.supported && out.crosscheck.a_proxied_ok && !out.crosscheck.b_proxied_ok);
    writeJson("phase1.json", out);
    cdp.close();
    return;
  }

  if (PHASE === "probe-global") {
    // 进程级 --proxy-server 对照：证明"记账代理 + 固定内容源 + 探针域名"这条链路本身是通的
    const step = await navigate(cdp, undefined, "http://h2-probe-g.test/");
    const out = {
      phase: PHASE,
      at: new Date().toISOString(),
      chromium,
      port: CDP_PORT,
      step,
      probe_chain_ok: Boolean(step.proxied_ok),
    };
    writeJson("probe-global.json", out);
    cdp.close();
    return;
  }

  if (PHASE === "phase2-g") {
    // 代理已死：进程级 --proxy-server 必须让请求失败（不许静默直连）
    const out = { phase: PHASE, at: new Date().toISOString(), chromium, port: CDP_PORT };
    out.step = await navigate(cdp, undefined, "http://example.com/");
    out.failed_as_expected = !out.step.example_ok;
    out.silent_direct_fallback = Boolean(out.step.example_ok);
    writeJson("phase2-g.json", out);
    cdp.close();
    return;
  }

  if (PHASE === "phase2-p") {
    // 代理已死，同机两个对照：
    //   对照 context（不带代理）必须还能开 example.com → 证明网络本身没问题
    //   带代理 context 必须打不开 example.com → 证明它不是"没走代理只是碰巧失败"
    const p1 = JSON.parse(fs.readFileSync(`${DIR}/phase1.json`, "utf8"));
    const out = { phase: PHASE, at: new Date().toISOString(), chromium, port: CDP_PORT };
    if (p1.controlContextId) {
      out.step_control = await navigate(cdp, p1.controlContextId, "http://example.com/");
      out.control_network_ok = Boolean(out.step_control.example_ok);
    }
    if (p1.proxiedContextId) {
      out.step_proxied = await navigate(cdp, p1.proxiedContextId, "http://example.com/");
      out.proxied_context_loaded = Boolean(out.step_proxied.example_ok);
      out.silent_direct_fallback = Boolean(out.step_proxied.example_ok);
    }
    // 本机内容源和记账代理是同一个进程（probe-proxy.py），代理被杀它也就没了，
    // 所以这里不再做"本机页面"对照——control_network_ok 已经证明浏览器网络栈正常。
    out.fail_closed = Boolean(out.control_network_ok && !out.proxied_context_loaded);
    writeJson("phase2-p.json", out);
    cdp.close();
    return;
  }

  writeJson(`${PHASE}.json`, { phase: PHASE, fatal: `未知阶段 ${PHASE}` });
  process.exit(2);
}

main().catch((e) => {
  writeJson(`${PHASE}.json`, { phase: PHASE, fatal: String(e?.stack || e) });
  process.exit(1);
});
