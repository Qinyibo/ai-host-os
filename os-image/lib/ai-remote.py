#!/usr/bin/env python3
"""ai-remote.py —— AI Host OS 远程控制台（socket 激活，无人访问时零进程）

由 ai-remote.socket 拉起：systemd 把监听套接字作为 fd 3 传进来，本进程只处理当前连接，
空闲 IDLE_EXIT 秒后自动退出（下一个连接再由 systemd 拉起）。

安全：
  * 必须带正确的 6 位配对码（/run/ai-host/pair.json，由 ai-fused 生成，5 分钟有效）
  * 连续失败 5 次锁 5 分钟
  * 只监听局域网（socket 单元里绑 0.0.0.0，nftables 在镜像里默认可只放局域网段）
"""
import http.server
import json
import os
import socket
import subprocess
import sys
import threading
import time
import urllib.parse

STATE = "/run/ai-host"
PAIR = f"{STATE}/pair.json"
FAIL = f"{STATE}/pair.fail.json"
IDLE_EXIT = 90
MAX_FAIL = 5
LOCK_SEC = 300

last_hit = time.time()
lock = threading.Lock()


def load_pair():
    try:
        with open(PAIR) as f:
            d = json.load(f)
        return d if d.get("expires", 0) > time.time() else None
    except Exception:
        return None


def fail_state():
    try:
        with open(FAIL) as f:
            return json.load(f)
    except Exception:
        return {"n": 0, "until": 0}


def save_fail(d):
    try:
        os.makedirs(STATE, exist_ok=True)
        with open(FAIL, "w") as f:
            json.dump(d, f)
        os.chmod(FAIL, 0o600)
    except Exception:
        pass


def check_code(code):
    """返回 (ok, 原因)。失败计数 + 锁定。"""
    st = fail_state()
    now = time.time()
    if st.get("until", 0) > now:
        return False, f"尝试次数过多，锁定到 {int(st['until'] - now)} 秒后"
    p = load_pair()
    if not p:
        return False, "配对码已过期，请在屏幕上重新取一个"
    if code and code == p.get("code"):
        save_fail({"n": 0, "until": 0})
        return True, ""
    st["n"] = st.get("n", 0) + 1
    if st["n"] >= MAX_FAIL:
        st = {"n": 0, "until": now + LOCK_SEC}
        save_fail(st)
        return False, "配对码错误太多次，锁定 5 分钟"
    save_fail(st)
    return False, f"配对码错误（还剩 {MAX_FAIL - st['n']} 次）"


def sh(cmd, timeout=15):
    try:
        r = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=timeout)
        return r.returncode, (r.stdout or "") + (r.stderr or "")
    except subprocess.TimeoutExpired:
        return 124, f"命令超时（>{timeout}s）"
    except Exception as e:
        return 1, f"执行失败: {e}"


def status_json():
    mem = {}
    with open("/proc/meminfo") as f:
        for line in f:
            k, v = line.split(":", 1)
            if k in ("MemTotal", "MemAvailable"):
                mem[k] = int(v.split()[0]) // 1024
    load = os.getloadavg()
    up = float(open("/proc/uptime").read().split()[0])
    rc1, svc = sh("systemctl is-active ai-fused ai-remote.socket 2>/dev/null | tr '\\n' ' '")
    rc2, ip = sh("ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.*src \\([0-9.]*\\).*/\\1/p' | head -1")
    return {
        "ok": True,
        "ip": ip.strip() or "127.0.0.1",
        "mem_total_mb": mem.get("MemTotal", 0),
        "mem_avail_mb": mem.get("MemAvailable", 0),
        "load": [round(x, 2) for x in load],
        "uptime_s": int(up),
        "services": svc.strip(),
    }


PAGE = """<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>AI Host OS · 远程</title>
<style>
:root{--paper:#f5f3ea;--ink:#28342c;--muted:#586256;--line:#d0cfc1;--accent:#355749}
body{margin:0;font:15px/1.5 -apple-system,"PingFang SC","Microsoft YaHei",sans-serif;background:var(--paper);color:var(--ink);padding:20px}
h1{font-size:18px;margin:0 0 14px}
.card{background:#fbfaf3;border:1px solid var(--line);border-radius:12px;padding:14px 16px;margin-bottom:14px}
.k{color:var(--muted);font-size:13px}
button{background:var(--accent);color:#fff;border:0;border-radius:8px;padding:8px 14px;font:inherit;cursor:pointer}
input{font:inherit;padding:8px 10px;border:1px solid var(--line);border-radius:8px;width:min(560px,80%)}
pre{background:#fff;border:1px solid var(--line);border-radius:8px;padding:10px;white-space:pre-wrap;word-break:break-all;max-height:340px;overflow:auto}
img{max-width:100%;border:1px solid var(--line);border-radius:8px}
.err{color:#8a2b2b}
</style></head><body>
<h1>AI Host OS · 远程控制台</h1>
<div class="card" id="gate">
  <div class="k">输入屏幕上看得到的 6 位配对码</div>
  <input id="code" inputmode="numeric" maxlength="6" placeholder="000000">
  <button onclick="pair()">连接</button>
  <div id="gerr" class="err"></div>
</div>
<div id="main" style="display:none">
  <div class="card"><b>状态</b><div id="status" class="k">读取中…</div></div>
  <div class="card"><b>命令</b><br><br>
    <input id="cmd" placeholder="例如 uptime / free -m">
    <button onclick="run()">执行</button>
    <pre id="out">（输出会显示在这里）</pre>
  </div>
  <div class="card"><b>桌面截图</b><br><br>
    <button onclick="shot()">抓一张</button>
    <div id="shotbox"></div>
  </div>
</div>
<script>
let CODE = sessionStorage.getItem('ai.remote.code') || '';
// 支持 http://host:8080/?code=123456 直接连（手机上扫码/贴链接更方便）
const urlCode = new URLSearchParams(location.search).get('code');
if (urlCode) { CODE = urlCode; }
function withCode(u){ return u + (u.includes('?')?'&':'?') + 'code=' + encodeURIComponent(CODE); }
async function pair(){
  const typed = document.getElementById('code').value.trim();
  if (typed) { CODE = typed; }
  if (!CODE) { document.getElementById('gerr').textContent = '请输入 6 位配对码'; return; }
  const r = await fetch(withCode('/api/status'));
  if(!r.ok){ document.getElementById('gerr').textContent = (await r.text()); return; }
  sessionStorage.setItem('ai.remote.code', CODE);
  document.getElementById('gate').style.display='none';
  document.getElementById('main').style.display='block';
  paint(await r.json());
}
function paint(s){
  document.getElementById('status').innerHTML =
    'IP <b>'+s.ip+'</b> · 内存 <b>'+s.mem_avail_mb+' / '+s.mem_total_mb+' MB 可用</b>'+
    ' · 负载 '+s.load.join(' / ')+' · 已开机 '+Math.round(s.uptime_s/60)+' 分钟'+
    '<br>服务：'+s.services;
}
async function refresh(){ const r = await fetch(withCode('/api/status')); if(r.ok) paint(await r.json()); }
async function run(){
  const c = document.getElementById('cmd').value.trim(); if(!c) return;
  document.getElementById('out').textContent = '执行中…';
  const r = await fetch(withCode('/api/cmd'), {method:'POST', headers:{'Content-Type':'application/json'},
    body: JSON.stringify({cmd:c})});
  const t = await r.text();
  try { const j = JSON.parse(t); document.getElementById('out').textContent =
    '$ '+c+'\\n[exit '+j.rc+']\\n'+(j.out||''); }
  catch(e){ document.getElementById('out').textContent = t; }
}
async function shot(){
  const r = await fetch(withCode('/api/shot'));
  if(!r.ok){ document.getElementById('shotbox').textContent = await r.text(); return; }
  const b = await r.blob();
  document.getElementById('shotbox').innerHTML = '<img src="'+URL.createObjectURL(b)+'" alt="桌面截图">';
}
if(CODE){ pair(); } else { document.getElementById('main').style.display='none'; }
setInterval(()=>{ if(CODE) refresh(); }, 5000);
</script></body></html>"""


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (time.strftime("%H:%M:%S"), fmt % args))

    def _send(self, code, ctype, body, extra=None):
        if isinstance(body, str):
            body = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        if extra:
            for k, v in extra.items():
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _q(self):
        u = urllib.parse.urlparse(self.path)
        return u.path, urllib.parse.parse_qs(u.query)

    def do_GET(self):
        global last_hit
        last_hit = time.time()
        path, qs = self._q()
        if path == "/":
            return self._send(200, "text/html; charset=utf-8", PAGE)
        code = (qs.get("code") or [""])[0]
        if path == "/api/status":
            ok, why = check_code(code)
            if not ok:
                return self._send(401, "text/plain; charset=utf-8", why)
            return self._send(200, "application/json", json.dumps(status_json(), ensure_ascii=False))
        if path == "/api/shot":
            ok, why = check_code(code)
            if not ok:
                return self._send(401, "text/plain; charset=utf-8", why)
            rc, out = sh('su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 HOME=/var/lib/ai-shell; '
                         'grim -o Virtual-1 /tmp/remote-shot.png"', timeout=20)
            if rc != 0 or not os.path.exists("/tmp/remote-shot.png"):
                return self._send(500, "text/plain; charset=utf-8", "截图失败: " + out)
            with open("/tmp/remote-shot.png", "rb") as f:
                return self._send(200, "image/png", f.read())
        return self._send(404, "text/plain; charset=utf-8", "not found")

    def do_POST(self):
        global last_hit
        last_hit = time.time()
        path, qs = self._q()
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b"{}"
        if path != "/api/cmd":
            return self._send(404, "text/plain; charset=utf-8", "not found")
        code = (qs.get("code") or [""])[0]
        ok, why = check_code(code)
        if not ok:
            return self._send(401, "text/plain; charset=utf-8", why)
        try:
            doc = json.loads(raw or b"{}")
        except Exception:
            doc = {}
        cmd = (doc.get("cmd") or "").strip()
        if not cmd:
            return self._send(400, "text/plain; charset=utf-8", "cmd 为空")
        rc, out = sh(cmd, timeout=20)
        return self._send(200, "application/json", json.dumps({"rc": rc, "out": out[-8000:]}, ensure_ascii=False))


def idle_watchdog(httpd):
    while True:
        time.sleep(5)
        if time.time() - last_hit > IDLE_EXIT:
            httpd.shutdown()
            return


def main():
    listen_fd = 3  # systemd socket activation
    try:
        sock = socket.socket(fileno=listen_fd)
    except OSError:
        # 手动运行（调试）：自己绑 8080
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind(("0.0.0.0", 8080))
    sock.settimeout(None)
    httpd = http.server.HTTPServer(("0.0.0.0", 0), Handler, bind_and_activate=False)
    httpd.socket = sock
    threading.Thread(target=idle_watchdog, args=(httpd,), daemon=True).start()
    sys.stderr.write("ai-remote up (idle exit %ss)\n" % IDLE_EXIT)
    httpd.serve_forever()
    sys.stderr.write("ai-remote idle exit\n")


if __name__ == "__main__":
    main()
