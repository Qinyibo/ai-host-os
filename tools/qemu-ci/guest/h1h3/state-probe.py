#!/usr/bin/env python3
# H1/H3 spike 用的受控来源站（127.0.0.1:18090）。
#   /h1?mode=write  写四层状态（cookie / localStorage / sessionStorage / IndexedDB）+ 注册 SW + 写 Cache
#   /h1?mode=read   只读四层状态（不写，避免自己把自己救活）
#   /h3             指纹采集页（页面内 JS 采集，不用 CDP 返回值当结论）
#   /sw.js          Service Worker 脚本（只用于注册成功 + cache 写入）
#   /ok             H2 遗留的固定页（保持兼容）
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("H1_PORT", "18090"))

H1_WRITE = b"""<!doctype html><html><head><meta charset="utf-8"><title>H1</title></head><body>
<script>
localStorage.setItem('h1_ls','LS-VALUE');
sessionStorage.setItem('h1_ss','SS-VALUE');
document.cookie='h1_cookie=CK-VALUE; path=/; max-age=3600';
const req = indexedDB.open('h1db', 1);
req.onupgradeneeded = (e) => { const db=e.target.result; if(!db.objectStoreNames.contains('kv')) db.createObjectStore('kv'); };
req.onsuccess = (e) => {
  const db = e.target.result;
  const tx = db.transaction('kv','readwrite');
  tx.objectStore('kv').put('IDB-VALUE','k');
  tx.oncomplete = async () => {
    try { await navigator.serviceWorker.register('/sw.js'); } catch (err) {}
    try { const c = await caches.open('h1cache'); await c.put('/h1-cached', new Response('CACHED-VALUE')); } catch (err) {}
    document.title = 'H1-WRITTEN';
  };
  tx.onerror = () => { document.title='H1-TXERR'; };
};
req.onerror = () => { document.title='H1-IDBERR'; };
</script>H1 write</body></html>"""

H1_READ = b"""<!doctype html><html><head><meta charset="utf-8"><title>H1-READ</title></head><body>
<script>
window.__h1 = null;
(async () => {
  const out = {};
  out.cookie = document.cookie || '';
  out.localStorage = localStorage.getItem('h1_ls');
  out.sessionStorage = sessionStorage.getItem('h1_ss');
  try {
    const dbs = await indexedDB.databases();
    const has = dbs.some((d) => d.name === 'h1db');
    if (!has) { out.idb_exists = false; out.idb_value = null; }
    else {
      out.idb_exists = true;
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
  } catch (e) { out.idb_exists = null; out.idb_value = null; out.idb_error = String(e); }
  try { out.cache_keys = await caches.keys(); } catch (e) { out.cache_keys = null; }
  try { out.cache_value = await (await caches.match('/h1-cached'))?.text() ?? null; } catch (e) { out.cache_value = null; }
  try { out.sw_regs = (await navigator.serviceWorker.getRegistrations()).length; } catch (e) { out.sw_regs = null; }
  window.__h1 = out;
  document.title = 'H1-READ-DONE';
})();
</script>H1 read</body></html>"""

H3_PAGE = b"""<!doctype html><html><head><meta charset="utf-8"><title>H3</title></head><body>
<script>
window.__fp = null;
(async () => {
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
  window.__fp = {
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
  };
  document.title = 'H3-DONE';
})();
</script>H3</body></html>"""

SW_JS = b"""self.addEventListener('install', (e) => self.skipWaiting());
self.addEventListener('activate', (e) => e.waitUntil(self.clients.claim()));
"""

OK_PAGE = b"<html><head><title>PROXIED-OK</title></head><body>PROXIED-OK</body></html>"


class H(BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/h1":
            body = H1_WRITE if "mode=write" in self.path else H1_READ
            ctype = "text/html; charset=utf-8"
        elif path == "/h3":
            body, ctype = H3_PAGE, "text/html; charset=utf-8"
        elif path == "/sw.js":
            body, ctype = SW_JS, "application/javascript"
        else:
            body, ctype = OK_PAGE, "text/html; charset=utf-8"
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


if __name__ == "__main__":
    print(f"state-probe on 127.0.0.1:{PORT}", flush=True)
    ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
