// H1 spike：登录态到底能活多久（机制测，不碰真店）
//
// 走池的真实路径：建 context → 页面写四层状态 → 导出 cookie（Storage.getCookies）
// → disposeBrowserContext → 重建 context → 回灌 cookie → 重开页面 → 逐层断言。
// 再测两条"能不能补"：localStorage 用 DOMStorage 导出/回灌；IndexedDB 有没有任何导出通道。
import fs from "node:fs";

const CDP_PORT = Number(process.env.CDP_PORT || 9336);
const DIR = process.env.H2_DIR || "/tmp/h2";
const ORIGIN = `http://127.0.0.1:${process.env.H1_PORT || 18090}`;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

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

async function evalIn(cdp, sessionId, expression, awaitPromise = true) {
  const r = await cdp.send("Runtime.evaluate", { expression, returnByValue: true, awaitPromise }, sessionId);
  if (r && r.exceptionDetails) throw new Error("页面异常: " + JSON.stringify(r.exceptionDetails).slice(0, 300));
  return r && r.result ? r.result.value : null;
}

async function waitFor(cdp, sessionId, predicate, tries = 60) {
  for (let i = 0; i < tries; i++) {
    try {
      if (await evalIn(cdp, sessionId, `Boolean(${predicate})`, false)) return true;
    } catch {}
    await sleep(200);
  }
  return false;
}

async function openPage(cdp, browserContextId, url) {
  const { targetId } = await cdp.send("Target.createTarget", { url: "about:blank", browserContextId });
  const { sessionId } = await cdp.send("Target.attachToTarget", { targetId, flatten: true });
  const nav = await cdp.send("Page.navigate", { url }, sessionId);
  return { targetId, sessionId, errorText: nav && nav.errorText ? nav.errorText : null };
}

const READ_ALL = `(async () => {
  const out = {};
  out.cookie = document.cookie || '';
  out.localStorage = localStorage.getItem('h1_ls');
  out.sessionStorage = sessionStorage.getItem('h1_ss');
  try {
    const dbs = await indexedDB.databases();
    const has = dbs.some((d) => d.name === 'h1db');
    out.idb_exists = has;
    out.idb_value = null;
    if (has) {
      out.idb_value = await new Promise((res) => {
        const r = indexedDB.open('h1db', 1);
        r.onerror = () => res(null);
        r.onsuccess = (e) => {
          const db = e.target.result;
          if (!db.objectStoreNames.contains('kv')) { res(null); return; }
          const q = db.transaction('kv','readonly').objectStore('kv').get('k');
          q.onsuccess = () => res(q.result || null);
          q.onerror = () => res(null);
        };
      });
    }
  } catch (e) { out.idb_exists = null; out.idb_error = String(e); }
  try { out.cache_keys = await caches.keys(); } catch (e) { out.cache_keys = null; }
  try { out.cache_value = (await caches.match('/h1-cached')) ? await (await caches.match('/h1-cached')).text() : null; } catch (e) { out.cache_value = null; }
  try { out.sw_regs = (await navigator.serviceWorker.getRegistrations()).length; } catch (e) { out.sw_regs = null; }
  return JSON.stringify(out);
})()`;

const IDB_REIMPORT = `(async () => {
  await new Promise((res, rej) => {
    const r = indexedDB.open('h1db', 1);
    r.onupgradeneeded = (e) => { const db = e.target.result; if (!db.objectStoreNames.contains('kv')) db.createObjectStore('kv'); };
    r.onerror = () => rej(new Error('open failed'));
    r.onsuccess = (e) => {
      const db = e.target.result;
      const tx = db.transaction('kv','readwrite');
      tx.objectStore('kv').put('IDB-VALUE','k');
      tx.oncomplete = () => res(true);
      tx.onerror = () => rej(new Error('put failed'));
    };
  });
  return 'IDB-REIMPORTED';
})()`;

async function main() {
  const ver = await version();
  const out = {
    phase: "h1",
    at: new Date().toISOString(),
    origin: ORIGIN,
    chromium: ver ? { Browser: ver.Browser, ProtocolVersion: ver["Protocol-Version"] } : null,
  };
  if (!ver) { fs.writeFileSync(`${DIR}/h1-raw.json`, JSON.stringify(out, null, 2)); process.exit(2); }
  const cdp = new Cdp(ver.webSocketDebuggerUrl);
  await cdp.open();

  // ---------- C1：写四层 ----------
  const c1 = (await cdp.send("Target.createBrowserContext", { disposeOnDetach: false })).browserContextId;
  const p1 = await openPage(cdp, c1, `${ORIGIN}/h1?mode=write`);
  const wrote = await waitFor(cdp, p1.sessionId, "document.title === 'H1-WRITTEN'");
  out.write_ok = wrote;
  const before = JSON.parse(await evalIn(cdp, p1.sessionId, READ_ALL));
  out.before_dispose = before;

  // ---------- 导出通道 ----------
  const { cookies } = await cdp.send("Storage.getCookies", { browserContextId: c1 });
  out.channels = { cookies_exported: cookies.length, cookies };

  await cdp.send("DOMStorage.enable", {}, p1.sessionId).catch(() => {});
  const storageId = { securityOrigin: ORIGIN, isLocalStorage: true };
  let lsItems = null, lsErr = null;
  try {
    const r = await cdp.send("DOMStorage.getDOMStorageItems", { storageId }, p1.sessionId);
    lsItems = r.entries;
  } catch (e) { lsErr = String(e.message || e); }
  out.channels.domstorage = { supported: lsItems !== null, items: lsItems, error: lsErr };

  // IndexedDB：CDP 协议里没有 IndexedDB 域 —— 记录事实，并测 JS 层能不能读出来（有损通道）
  out.channels.indexeddb = {
    cdp_domain: false,
    note: "CDP 没有 IndexedDB 域；页面内 JS 能读到记录，但没有通用导出/回灌格式（需要站点自己的 schema 知识）",
    js_readable: before.idb_value !== null,
  };

  // ---------- 拆掉 C1 ----------
  await cdp.send("Target.closeTarget", { targetId: p1.targetId }).catch(() => {});
  await cdp.send("Target.disposeBrowserContext", { browserContextId: c1 }).catch(() => {});

  // ---------- C2：只回灌 cookie（池现在的真实行为）----------
  const c2 = (await cdp.send("Target.createBrowserContext", { disposeOnDetach: false })).browserContextId;
  const minimal = cookies.map((c) => ({
    name: c.name, value: c.value, domain: c.domain, path: c.path,
    expires: c.expires, httpOnly: c.httpOnly, secure: c.secure, sameSite: c.sameSite,
  }));
  await cdp.send("Storage.setCookies", { cookies: minimal, browserContextId: c2 }).catch((e) => { out.channels.set_cookies_error = String(e.message || e); });
  const p2 = await openPage(cdp, c2, `${ORIGIN}/h1?mode=read`);
  await waitFor(cdp, p2.sessionId, "document.title === 'H1-READ-DONE'");
  const afterCookies = JSON.parse(await evalIn(cdp, p2.sessionId, READ_ALL));
  out.after_cookie_restore = afterCookies;

  // ---------- 补试 1：DOMStorage 回灌 localStorage ----------
  let lsRestored = null;
  try {
    await cdp.send("DOMStorage.enable", {}, p2.sessionId);
    for (const [k, v] of (lsItems || [])) {
      await cdp.send("DOMStorage.setDOMStorageItem", { storageId, key: k, value: v }, p2.sessionId);
    }
    await cdp.send("Page.reload", {}, p2.sessionId);
    await waitFor(cdp, p2.sessionId, "document.title === 'H1-READ-DONE'");
    lsRestored = (JSON.parse(await evalIn(cdp, p2.sessionId, READ_ALL))).localStorage;
  } catch (e) { out.channels.domstorage_restore_error = String(e.message || e); }
  out.after_domstorage_restore = { localStorage: lsRestored };

  // ---------- 补试 2：IndexedDB 用页面内 JS 回灌（证明"有损通道"存在，但不是通用机制）----------
  let idbRestored = null;
  try {
    await evalIn(cdp, p2.sessionId, IDB_REIMPORT);
    idbRestored = (JSON.parse(await evalIn(cdp, p2.sessionId, READ_ALL))).idb_value;
  } catch (e) { out.channels.idb_reimport_error = String(e.message || e); }
  out.after_idb_js_reimport = { idb_value: idbRestored };

  // ---------- 断言 ----------
  out.assertions = {
    cookie_survives: /h1_cookie=CK-VALUE/.test(afterCookies.cookie || ""),
    localStorage_survives_native: afterCookies.localStorage === "LS-VALUE",
    localStorage_restorable_via_domstorage: lsRestored === "LS-VALUE",
    sessionStorage_survives: afterCookies.sessionStorage === "SS-VALUE",
    indexeddb_survives: afterCookies.idb_value === "IDB-VALUE",
    indexeddb_restorable_via_js: idbRestored === "IDB-VALUE",
    sw_cache_survives: Array.isArray(afterCookies.cache_keys) && afterCookies.cache_keys.length > 0,
    sw_registration_survives: Number(afterCookies.sw_regs || 0) > 0,
  };

  fs.writeFileSync(`${DIR}/h1-raw.json`, JSON.stringify(out, null, 2));
  console.log(JSON.stringify({ assertions: out.assertions, channels: { domstorage: !!out.channels.domstorage.supported, cookies: cookies.length } }, null, 2));
  cdp.close();
}

main().catch((e) => {
  try { fs.writeFileSync(`${DIR}/h1-raw.json`, JSON.stringify({ phase: "h1", fatal: String(e?.stack || e) }, null, 2)); } catch {}
  process.exit(1);
});
