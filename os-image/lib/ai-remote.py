#!/usr/bin/env python3
"""ai-remote.py —— AI Host OS 远程控制台 v2（AI 接入优先）

由 ai-remote.socket 拉起（systemd 把监听套接字作为 fd 3 传进来），空闲 IDLE_EXIT 秒后自动退出。

为什么要 v2：用户说「远程控制台重点是方便 AI 接入」。所以对外只暴露一套 REST + 一个
MCP Streamable HTTP 端点，人用网页只是这套 API 的一个前端。

认证（两层，别混）：
  1. 配对码（/run/ai-host/pair.json，由 ai-fused 生成，5 分钟有效，连续失败 5 次锁 5 分钟）
     —— 只用来**换长期 API token**。
  2. 长期 API token（`Authorization: Bearer ai_…`）
     —— 所有 /api/v1/* 与 /mcp 都认它；可多客户端（各自 label）、可撤销。

MCP：无状态 Streamable HTTP（POST /mcp 一问一答，不走 SSE 分片）。
  支持 initialize / notifications/initialized / tools/list / tools/call；只实现 tools。

错误统一：{"error": {"code": "...", "message": "..."}}
"""
import base64
import hashlib
import http.server
import json
import os
import re
import secrets
import socket
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request

STATE = "/run/ai-host"
PAIR = f"{STATE}/pair.json"
FAIL = f"{STATE}/pair.fail.json"
MCP_FILE = f"{STATE}/mcp.json"
UI_PORT = f"{STATE}/ui.port"
UI_TOKEN = f"{STATE}/ui.token"
TOKEN_DIR = "/var/lib/ai-host/remote"
TOKEN_FILE = f"{TOKEN_DIR}/tokens.json"
IDLE_EXIT = 90
MAX_FAIL = 5
LOCK_SEC = 300
MCP_PORT = 8080
MAX_LOG_LINES = 500
MAX_EXEC_SEC = 120
SERVER_NAME = "ai-host-os"
SERVER_VERSION = "2.0.0"
MCP_PROTOCOL = "2025-06-18"

lock = threading.Lock()
last_hit = time.time()


# ---------------- 通用 ----------------
def now():
    return int(time.time())


def err(code, message):
    return {"error": {"code": code, "message": message}}


def sh(cmd, timeout=15):
    t0 = time.time()
    try:
        r = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=timeout)
        out = (r.stdout or "") + (r.stderr or "")
        return r.returncode, out, int((time.time() - t0) * 1000)
    except subprocess.TimeoutExpired:
        return 124, f"命令超时（>{timeout}s）", int((time.time() - t0) * 1000)
    except Exception as e:  # noqa: BLE001
        return 1, f"执行失败: {e}", int((time.time() - t0) * 1000)


def local_ip():
    rc, out, _ = sh("ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.*src \\([0-9.]*\\).*/\\1/p' | head -1")
    out = out.strip()
    return out if out else "127.0.0.1"


# ---------------- 配对码（只用于换 token） ----------------
def load_pair():
    try:
        with open(PAIR) as f:
            d = json.load(f)
        return d if d.get("expires", 0) > time.time() else None
    except Exception:  # noqa: BLE001
        return None


def fail_state():
    try:
        with open(FAIL) as f:
            return json.load(f)
    except Exception:  # noqa: BLE001
        return {"n": 0, "until": 0}


def save_fail(d):
    try:
        os.makedirs(STATE, exist_ok=True)
        with open(FAIL, "w") as f:
            json.dump(d, f)
        os.chmod(FAIL, 0o600)
    except Exception:  # noqa: BLE001
        pass


def check_code(code):
    """返回 (ok, 原因)。失败计数 + 锁定。"""
    st = fail_state()
    t = time.time()
    if st.get("until", 0) > t:
        return False, f"尝试次数过多，锁定到 {int(st['until'] - t)} 秒后"
    p = load_pair()
    if not p:
        return False, "配对码已过期，请在屏幕上重新取一个"
    if code and code == p.get("code"):
        save_fail({"n": 0, "until": 0})
        return True, ""
    st["n"] = st.get("n", 0) + 1
    if st["n"] >= MAX_FAIL:
        save_fail({"n": 0, "until": t + LOCK_SEC})
        return False, "配对码错误太多次，锁定 5 分钟"
    save_fail(st)
    return False, f"配对码错误（还剩 {MAX_FAIL - st['n']} 次）"


# ---------------- 长期 token ----------------
def load_tokens():
    try:
        with open(TOKEN_FILE) as f:
            d = json.load(f)
        return d if isinstance(d, dict) else {"tokens": []}
    except Exception:  # noqa: BLE001
        return {"tokens": []}


def save_tokens(d):
    os.makedirs(TOKEN_DIR, exist_ok=True)
    tmp = TOKEN_FILE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(d, f, ensure_ascii=False, indent=1)
    os.chmod(tmp, 0o600)
    os.replace(tmp, TOKEN_FILE)
    try:
        os.chmod(TOKEN_DIR, 0o700)
    except Exception:  # noqa: BLE001
        pass


def hash_token(tok):
    return hashlib.sha256(tok.encode()).hexdigest()


def create_token(label="ai-client"):
    with lock:
        d = load_tokens()
        tok = "ai_" + secrets.token_urlsafe(30)
        rec = {
            "id": "tk_" + secrets.token_hex(4),
            "label": re.sub(r"[^\w\u4e00-\u9fff .-]", "", label)[:40] or "ai-client",
            "sha256": hash_token(tok),
            "created": now(),
            "last_used": 0,
        }
        d.setdefault("tokens", []).append(rec)
        save_tokens(d)
    return rec, tok


def revoke_token(tid):
    with lock:
        d = load_tokens()
        before = len(d.get("tokens", []))
        d["tokens"] = [t for t in d.get("tokens", []) if t.get("id") != tid]
        save_tokens(d)
    return len(d.get("tokens", [])) != before


def verify_token(tok):
    if not tok:
        return None
    h = hash_token(tok)
    with lock:
        d = load_tokens()
        for t in d.get("tokens", []):
            if secrets.compare_digest(t.get("sha256", ""), h):
                t["last_used"] = now()
                save_tokens(d)
                return t
    return None


def token_list():
    d = load_tokens()
    return [
        {"id": t["id"], "label": t.get("label", ""), "created": t.get("created", 0),
         "last_used": t.get("last_used", 0)}
        for t in d.get("tokens", [])
    ]


def qr_svg(data):
    """二维码（SVG，矢量、无外网依赖）。缺 python3-qrcode 时返回空串，页面只显示链接。"""
    try:
        import qrcode
        import qrcode.image.svg

        img = qrcode.make(data, image_factory=qrcode.image.svg.SvgPathImage, border=1, box_size=10)
        import io

        buf = io.BytesIO()
        img.save(buf)
        return buf.getvalue().decode()
    except Exception:  # noqa: BLE001
        return ""


def write_mcp_info():
    """把「屏幕上一行」需要的 MCP 地址 + token + 二维码写到 /run/ai-host/mcp.json。

    token 只在屏幕（本机 UI）显示，不进 URL、不进日志：
      * 文件 0600，只有 root 与本地 UI 服务进程能读（ai-fused 用 X-Ai-Token 才下发到页面）
    """
    with lock:
        d = load_tokens()
        screen = next((t for t in d.get("tokens", []) if t.get("label") == "screen"), None)
    if screen is None:
        rec, tok = create_token("screen")
        screen = {"id": rec["id"], "sha256": rec["sha256"]}
    else:
        # 已存在 screen token：明文只在创建时写过一次，之后不再回读；若文件丢了就重建一个
        tok = None
        try:
            with open(MCP_FILE) as f:
                old = json.load(f)
            if old.get("token"):
                tok = old["token"]
        except Exception:  # noqa: BLE001
            tok = None
        if not tok:
            revoke_token(screen["id"])
            rec, tok = create_token("screen")
            screen = {"id": rec["id"], "sha256": rec["sha256"]}

    ip = local_ip()
    url = f"http://{ip}:{MCP_PORT}/mcp"
    line = f"MCP {url}  token: {tok}"
    doc = {"url": url, "token": tok, "line": line, "ip": ip,
           "token_id": screen["id"], "qr_svg": qr_svg(line), "generated_at": now()}
    try:
        os.makedirs(STATE, exist_ok=True)
        with open(MCP_FILE, "w") as f:
            json.dump(doc, f, ensure_ascii=False)
        os.chmod(MCP_FILE, 0o600)
    except Exception:  # noqa: BLE001
        pass
    return doc


# ---------------- 业务能力 ----------------
def state_json():
    mem = {}
    with open("/proc/meminfo") as f:
        for line in f:
            k, v = line.split(":", 1)
            if k in ("MemTotal", "MemAvailable"):
                mem[k] = int(v.split()[0]) // 1024
    load = os.getloadavg()
    up = float(open("/proc/uptime").read().split()[0])
    _, svc, _ = sh("systemctl is-active ai-fused ai-remote.socket ai-shell-kiosk 2>/dev/null | tr '\\n' ' '")
    _, disk, _ = sh("df -m / | awk 'NR==2{print $2\" \"$4}'")
    d = (disk.strip().split() or ["0", "0"])
    return {
        "ok": True,
        "ip": local_ip(),
        "hostname": socket.gethostname(),
        "mem_total_mb": mem.get("MemTotal", 0),
        "mem_avail_mb": mem.get("MemAvailable", 0),
        "load": [round(x, 2) for x in load],
        "uptime_s": int(up),
        "disk_total_mb": int(d[0]) if d and d[0].isdigit() else 0,
        "disk_free_mb": int(d[1]) if len(d) > 1 and d[1].isdigit() else 0,
        "services": svc.strip(),
        "mcp": {"url": f"http://{local_ip()}:{MCP_PORT}/mcp", "auth": "Authorization: Bearer <token>"},
        "time": now(),
    }


def exec_json(cmd, timeout_s):
    if not cmd or not cmd.strip():
        return 400, err("BAD_REQUEST", "cmd 不能为空")
    try:
        t = int(timeout_s) if timeout_s is not None else 20
    except Exception:  # noqa: BLE001
        t = 20
    t = max(1, min(t, MAX_EXEC_SEC))
    rc, out, ms = sh(cmd, timeout=t)
    return 200, {"ok": rc == 0, "rc": rc, "out": out[-16000:], "duration_ms": ms, "timeout_s": t}


def screenshot_png():
    rc, out, _ = sh(
        'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell '
        'WAYLAND_DISPLAY=wayland-1 HOME=/var/lib/ai-shell; grim -o Virtual-1 /tmp/remote-shot.png"',
        timeout=20,
    )
    if rc != 0 or not os.path.exists("/tmp/remote-shot.png"):
        return None, f"截图失败: {out.strip()[:400]}"
    with open("/tmp/remote-shot.png", "rb") as f:
        return f.read(), ""


def logs_json(unit, lines):
    if not unit or not re.fullmatch(r"[A-Za-z0-9@._\\-]+", unit):
        return 400, err("BAD_REQUEST", "unit 名不合法")
    try:
        n = max(1, min(int(lines or 100), MAX_LOG_LINES))
    except Exception:  # noqa: BLE001
        n = 100
    rc, out, _ = sh(f"journalctl -u {unit} -n {n} --no-pager -o short-iso 2>&1", timeout=20)
    return 200, {"ok": rc == 0, "unit": unit, "lines": n, "log": out[-64000:]}


def ui_call(method, path, body=None, timeout=20):
    """代理到本机 ai-fused 的 UI API（/api/apps、/api/launch、/api/task_new…）。"""
    try:
        port = open(UI_PORT).read().strip()
        tok = open(UI_TOKEN).read().strip()
    except Exception as e:  # noqa: BLE001
        return 503, err("UI_UNAVAILABLE", f"读不到 /run/ai-host/ui.port 或 ui.token: {e}")
    url = f"http://127.0.0.1:{port}{path}"
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("X-Ai-Token", tok)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode() or "{}")
    except Exception as e:  # noqa: BLE001
        return 502, err("UI_ERROR", f"{e}")


def apps_list():
    return ui_call("GET", "/api/apps")


def apps_launch(app_id):
    if not app_id:
        return 400, err("BAD_REQUEST", "缺少 id")
    return ui_call("POST", "/api/launch", {"id": app_id})


def task_new(prompt, kind="browser"):
    if not prompt or not prompt.strip():
        return 400, err("BAD_REQUEST", "prompt 不能为空")
    return ui_call("POST", "/api/task_new", {"prompt": prompt, "kind": kind})


def tasks_list():
    return ui_call("GET", "/api/tasks")


# ---------------- MCP ----------------
TOOLS = [
    {
        "name": "state",
        "description": "主机的实时状态：IP、内存、负载、磁盘、关键服务、MCP 地址",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "exec",
        "description": "在主机的 root shell 里执行一条命令并返回真实输出（stdout+stderr）",
        "inputSchema": {
            "type": "object",
            "properties": {
                "cmd": {"type": "string", "description": "要执行的 shell 命令"},
                "timeout_s": {"type": "integer", "minimum": 1, "maximum": MAX_EXEC_SEC, "default": 20},
            },
            "required": ["cmd"],
        },
    },
    {
        "name": "logs",
        "description": "读某个 systemd unit 的 journal 日志",
        "inputSchema": {
            "type": "object",
            "properties": {
                "unit": {"type": "string", "description": "例如 ai-fused、ai-shell-kiosk"},
                "lines": {"type": "integer", "minimum": 1, "maximum": MAX_LOG_LINES, "default": 100},
            },
            "required": ["unit"],
        },
    },
    {
        "name": "apps_list",
        "description": "列出已安装的桌面应用（真扫 /usr/share/applications/*.desktop）",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "apps_launch",
        "description": "在桌面会话里启动一个已安装应用（只接受 apps_list 返回的 id）",
        "inputSchema": {
            "type": "object",
            "properties": {"id": {"type": "string", "description": "apps_list 里的 id，例如 pcmanfm.desktop"}},
            "required": ["id"],
        },
    },
    {
        "name": "task_new",
        "description": "给主机上的 AI 提交一句话任务（走 /ai/tasks/new 契约）",
        "inputSchema": {
            "type": "object",
            "properties": {"prompt": {"type": "string", "description": "一句话任务"}},
            "required": ["prompt"],
        },
    },
    {
        "name": "tasks_list",
        "description": "看任务看板数据（任务 id / 状态 / 接管项）",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "screenshot",
        "description": "抓一张当前桌面截图（PNG，返回 image 内容）",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
]


def mcp_call_tool(name, args):
    args = args or {}
    if name == "state":
        return [{"type": "text", "text": json.dumps(state_json(), ensure_ascii=False)}]
    if name == "exec":
        code, body = exec_json(args.get("cmd", ""), args.get("timeout_s"))
        return [{"type": "text", "text": json.dumps(body, ensure_ascii=False)}]
    if name == "logs":
        code, body = logs_json(args.get("unit", ""), args.get("lines", 100))
        return [{"type": "text", "text": json.dumps(body, ensure_ascii=False)}]
    if name == "apps_list":
        code, body = apps_list()
        return [{"type": "text", "text": json.dumps(body, ensure_ascii=False)}]
    if name == "apps_launch":
        code, body = apps_launch(args.get("id", ""))
        return [{"type": "text", "text": json.dumps(body, ensure_ascii=False)}]
    if name == "task_new":
        code, body = task_new(args.get("prompt", ""), args.get("kind", "browser"))
        return [{"type": "text", "text": json.dumps(body, ensure_ascii=False)}]
    if name == "tasks_list":
        code, body = tasks_list()
        return [{"type": "text", "text": json.dumps(body, ensure_ascii=False)}]
    if name == "screenshot":
        png, why = screenshot_png()
        if png is None:
            return [{"type": "text", "text": json.dumps(err("SCREENSHOT_FAILED", why), ensure_ascii=False)}]
        return [{"type": "image", "data": base64.b64encode(png).decode(), "mimeType": "image/png"}]
    raise KeyError(name)


def mcp_handle(msg):
    """一条 JSON-RPC 消息 → 响应 dict（通知类返回 None）。"""
    method = msg.get("method")
    mid = msg.get("id")
    params = msg.get("params") or {}

    def ok(result):
        return {"jsonrpc": "2.0", "id": mid, "result": result}

    def fail(code, message):
        return {"jsonrpc": "2.0", "id": mid, "error": {"code": code, "message": message}}

    if method in ("notifications/initialized", "notifications/cancelled"):
        return None
    if method == "initialize":
        return ok({
            "protocolVersion": MCP_PROTOCOL,
            "capabilities": {"tools": {"listChanged": False}},
            "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
        })
    if method == "ping":
        return ok({})
    if method == "tools/list":
        return ok({"tools": TOOLS})
    if method == "tools/call":
        name = params.get("name") or ""
        args = params.get("arguments") or {}
        try:
            content = mcp_call_tool(name, args)
        except KeyError:
            return fail(-32602, f"未知工具: {name}")
        except Exception as e:  # noqa: BLE001
            return fail(-32603, f"工具执行失败: {e}")
        return ok({"content": content, "isError": False})
    if method in ("resources/list", "prompts/list"):
        return fail(-32601, "本服务只实现 tools（resources/prompts 未实现）")
    return fail(-32601, f"未实现的方法: {method}")


def openapi():
    bearer = {"bearerAuth": []}

    def op(summary, body=None, params=None, resp="application/json"):
        o = {"summary": summary, "security": [bearer], "responses": {"200": {"description": "OK"}}}
        if body:
            o["requestBody"] = {"content": {"application/json": {"schema": body}}}
        if params:
            o["parameters"] = params
        return o

    s = {"type": "string"}
    i = {"type": "integer"}
    return {
        "openapi": "3.1.0",
        "info": {"title": "AI Host OS Remote API", "version": SERVER_VERSION,
                 "description": "AI 接入优先的远程控制面。认证：Authorization: Bearer ai_…（用配对码 POST /api/v1/pair 换取）。MCP 端点：POST /mcp"},
        "servers": [{"url": f"http://{local_ip()}:{MCP_PORT}"}],
        "components": {"securitySchemes": {"bearerAuth": {"type": "http", "scheme": "bearer"}}},
        "paths": {
            "/api/v1/pair": {"post": {"summary": "用屏幕配对码换长期 API token", "responses": {"200": {"description": "OK"}},
                                      "requestBody": {"content": {"application/json": {"schema": {"type": "object",
                                                    "properties": {"code": s, "label": s}, "required": ["code"]}}}}}},
            "/api/v1/tokens": {"get": op("列出 token（不含明文）")},
            "/api/v1/tokens/{id}": {"delete": op("撤销 token", params=[{"name": "id", "in": "path", "required": True, "schema": s}])},
            "/api/v1/state": {"get": op("主机状态")},
            "/api/v1/exec": {"post": op("执行命令", body={"type": "object",
                            "properties": {"cmd": s, "timeout_s": i}, "required": ["cmd"]})},
            "/api/v1/screenshot": {"get": op("桌面截图 PNG")},
            "/api/v1/logs": {"get": op("unit 日志", params=[
                {"name": "unit", "in": "query", "required": True, "schema": s},
                {"name": "lines", "in": "query", "schema": i}])},
            "/api/v1/apps": {"get": op("应用清单"),
                             "post": op("启动应用", body={"type": "object", "properties": {"id": s}, "required": ["id"]})},
            "/api/v1/tasks": {"get": op("任务看板"),
                              "post": op("提交任务", body={"type": "object", "properties": {"prompt": s}, "required": ["prompt"]})},
            "/mcp": {"post": {"summary": "MCP Streamable HTTP（JSON-RPC；initialize/tools/list/tools/call）",
                              "security": [bearer], "responses": {"200": {"description": "JSON-RPC 响应"}}}},
        },
    }


# ---------------- 人用网页（同一套 API 的前端） ----------------
PAGE = """<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>AI Host OS · 远程</title>
<style>
:root{--paper:#f5f3ea;--ink:#28342c;--muted:#586256;--line:#d0cfc1;--accent:#355749}
body{margin:0;font:15px/1.5 -apple-system,"PingFang SC","Microsoft YaHei",sans-serif;background:var(--paper);color:var(--ink);padding:20px}
h1{font-size:18px;margin:0 0 14px}
.card{background:#fbfaf3;border:1px solid var(--line);border-radius:12px;padding:14px 16px;margin-bottom:14px}
.k{color:var(--muted);font-size:13px}
button{background:var(--accent);color:#fff;border:0;border-radius:8px;padding:8px 14px;font:inherit;cursor:pointer}
button.ghost{background:#e9e6da;color:var(--ink)}
input,select{font:inherit;padding:8px 10px;border:1px solid var(--line);border-radius:8px;width:min(560px,80%)}
pre{background:#fff;border:1px solid var(--line);border-radius:8px;padding:10px;white-space:pre-wrap;word-break:break-all;max-height:320px;overflow:auto}
img{max-width:100%;border:1px solid var(--line);border-radius:8px}
.err{color:#8a2b2b}
code{background:#fff;border:1px solid var(--line);border-radius:6px;padding:1px 5px}
</style></head><body>
<h1>AI Host OS · 远程控制台</h1>
<div class="card" id="gate">
  <div class="k">输入屏幕上看得到的 6 位配对码，换一个长期 API token（AI 客户端用同一个 token）</div>
  <input id="code" inputmode="numeric" maxlength="6" placeholder="000000">
  <input id="label" placeholder="给这个客户端起个名字（可空）" style="width:min(320px,60%)">
  <button onclick="pair()">连接</button>
  <div id="gerr" class="err"></div>
</div>
<div id="main" style="display:none">
  <div class="card"><b>状态</b> <button class="ghost" onclick="refresh()">刷新</button><div id="status" class="k">读取中…</div></div>
  <div class="card"><b>命令</b><br><br>
    <input id="cmd" placeholder="例如 uptime / free -m">
    <button onclick="run()">执行</button>
    <pre id="out">（输出会显示在这里）</pre>
  </div>
  <div class="card"><b>桌面截图</b><br><br>
    <button onclick="shot()">抓一张</button>
    <div id="shotbox"></div>
  </div>
  <div class="card"><b>应用</b><br><br>
    <select id="apps"></select> <button onclick="launch()">启动</button>
    <pre id="appout"></pre>
  </div>
  <div class="card"><b>日志</b><br><br>
    <input id="unit" value="ai-fused" style="width:min(240px,40%)"> <button onclick="logs()">读 60 行</button>
    <pre id="logout"></pre>
  </div>
  <div class="card"><b>给 AI 的接入信息</b><div id="mcp" class="k"></div>
    <pre id="mcpline"></pre></div>
</div>
<script>
let TOK = sessionStorage.getItem('ai.tok') || '';
const H = () => ({'Authorization':'Bearer '+TOK,'Content-Type':'application/json'});
async function api(path, opt){
  const r = await fetch(path, Object.assign({headers:H()}, opt||{}));
  if(!r.ok){ let t = await r.text(); throw new Error('HTTP '+r.status+' '+t.slice(0,200)); }
  return r;
}
async function pair(){
  const code = document.getElementById('code').value.trim();
  const label = document.getElementById('label').value.trim() || 'web';
  const r = await fetch('/api/v1/pair',{method:'POST',headers:{'Content-Type':'application/json'},
    body:JSON.stringify({code,label})});
  if(!r.ok){ document.getElementById('gerr').textContent = (await r.text()).slice(0,300); return; }
  const j = await r.json();
  TOK = j.token; sessionStorage.setItem('ai.tok', TOK);
  document.getElementById('gate').style.display='none';
  document.getElementById('main').style.display='block';
  refresh(); loadApps(); mcpInfo();
}
async function refresh(){
  try{ const s = await (await api('/api/v1/state')).json();
    document.getElementById('status').innerHTML =
      'IP <b>'+s.ip+'</b> · 主机 <b>'+s.hostname+'</b> · 内存 <b>'+s.mem_avail_mb+' / '+s.mem_total_mb+' MB 可用</b>'+
      ' · 磁盘空闲 <b>'+s.disk_free_mb+' MB / '+s.disk_total_mb+' MB</b> · 负载 '+s.load.join(' / ')+
      ' · 已开机 '+Math.round(s.uptime_s/60)+' 分钟<br>服务：'+s.services;
  }catch(e){ document.getElementById('status').textContent = e.message; }
}
async function run(){
  const c = document.getElementById('cmd').value.trim(); if(!c) return;
  document.getElementById('out').textContent = '执行中…';
  try{ const j = await (await api('/api/v1/exec',{method:'POST',body:JSON.stringify({cmd:c})})).json();
    document.getElementById('out').textContent = '$ '+c+'\\n[exit '+j.rc+' · '+j.duration_ms+'ms]\\n'+(j.out||'');
  }catch(e){ document.getElementById('out').textContent = e.message; }
}
async function shot(){
  try{ const r = await api('/api/v1/screenshot'); const b = await r.blob();
    document.getElementById('shotbox').innerHTML = '<img src="'+URL.createObjectURL(b)+'" alt="桌面截图">';
  }catch(e){ document.getElementById('shotbox').textContent = e.message; }
}
async function loadApps(){
  try{ const j = await (await api('/api/v1/apps')).json();
    const sel = document.getElementById('apps'); sel.innerHTML='';
    (j.apps||[]).forEach(a=>{ const o=document.createElement('option'); o.value=a.id; o.textContent=a.name+' · '+a.category; sel.appendChild(o); });
  }catch(e){ document.getElementById('appout').textContent = e.message; }
}
async function launch(){
  const id = document.getElementById('apps').value; if(!id) return;
  try{ const j = await (await api('/api/v1/apps',{method:'POST',body:JSON.stringify({id})})).json();
    document.getElementById('appout').textContent = JSON.stringify(j,null,1);
  }catch(e){ document.getElementById('appout').textContent = e.message; }
}
async function logs(){
  const u = document.getElementById('unit').value.trim();
  try{ const j = await (await api('/api/v1/logs?unit='+encodeURIComponent(u)+'&lines=60')).json();
    document.getElementById('logout').textContent = j.log || JSON.stringify(j);
  }catch(e){ document.getElementById('logout').textContent = e.message; }
}
async function mcpInfo(){
  try{ const j = await (await api('/api/v1/state')).json();
    document.getElementById('mcp').innerHTML = '把这个填进任何支持 MCP 的客户端（Streamable HTTP）：';
    document.getElementById('mcpline').textContent = 'URL  ' + j.mcp.url + '\\nAUTH Authorization: Bearer ' + TOK;
  }catch(e){}
}
if(TOK){ document.getElementById('gate').style.display='none'; document.getElementById('main').style.display='block';
  refresh(); loadApps(); mcpInfo(); }
setInterval(()=>{ if(TOK) refresh(); }, 5000);
</script></body></html>"""


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (time.strftime("%H:%M:%S"), fmt % args))

    # ---- 基础 ----
    def _send(self, code, ctype, body, extra=None):
        if isinstance(body, str):
            body = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _json(self, code, doc):
        self._send(code, "application/json; charset=utf-8", json.dumps(doc, ensure_ascii=False))

    def _err(self, code, ecode, message, extra=None):
        self._json(code, err(ecode, message))

    def _q(self):
        u = urllib.parse.urlparse(self.path)
        return u.path, urllib.parse.parse_qs(u.query)

    def _bearer(self):
        h = self.headers.get("Authorization") or ""
        if h.lower().startswith("bearer "):
            return h[7:].strip()
        return (self.headers.get("X-Api-Token") or "").strip()

    def _auth(self):
        tok = verify_token(self._bearer())
        if not tok:
            self._err(401, "UNAUTHORIZED", "需要 Authorization: Bearer <api token>（用配对码 POST /api/v1/pair 换取）",
                      {"WWW-Authenticate": "Bearer"})
            return None
        return tok

    def _body(self, limit=1 << 20):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b"{}"
        try:
            return json.loads(raw or b"{}")
        except Exception:  # noqa: BLE001
            return {}

    # ---- GET ----
    def do_GET(self):
        global last_hit
        last_hit = time.time()
        path, qs = self._q()
        if path == "/":
            return self._send(200, "text/html; charset=utf-8", PAGE)
        if path in ("/api/openapi.json", "/openapi.json"):
            return self._json(200, openapi())
        if path == "/api/v1/pair-info":
            # 屏幕 UI 用：给 ai-fused 读 /run/ai-host/mcp.json 更方便，这里只是排错入口
            try:
                with open(MCP_FILE) as f:
                    d = json.load(f)
                d.pop("qr_svg", None)
                return self._json(200, {"ok": True, **d})
            except Exception:  # noqa: BLE001
                return self._err(404, "NOT_FOUND", "还没有生成过 MCP 接入信息")
        if path.startswith("/api/v1/"):
            if not self._auth():
                return
        if path == "/api/v1/state":
            return self._json(200, state_json())
        if path == "/api/v1/tokens":
            return self._json(200, {"ok": True, "tokens": token_list()})
        if path == "/api/v1/screenshot":
            png, why = screenshot_png()
            if png is None:
                return self._err(500, "SCREENSHOT_FAILED", why)
            return self._send(200, "image/png", png)
        if path == "/api/v1/logs":
            code, body = logs_json((qs.get("unit") or [""])[0], (qs.get("lines") or ["100"])[0])
            return self._json(code, body)
        if path == "/api/v1/apps":
            code, body = apps_list()
            return self._json(code, body)
        if path == "/api/v1/tasks":
            code, body = tasks_list()
            return self._json(code, body)
        if path == "/mcp":
            # 无状态传输：不提供 server→client 的 SSE 流
            return self._err(405, "METHOD_NOT_ALLOWED", "MCP 用 POST /mcp（无状态 Streamable HTTP）",
                             {"Allow": "POST, DELETE"})
        return self._err(404, "NOT_FOUND", "没有这个路径")

    # ---- POST ----
    def do_POST(self):
        global last_hit
        last_hit = time.time()
        path, qs = self._q()
        if path == "/api/v1/pair":
            doc = self._body()
            ok, why = check_code((doc.get("code") or "").strip())
            if not ok:
                return self._err(401, "PAIR_FAILED", why)
            rec, tok = create_token(doc.get("label") or "ai-client")
            write_mcp_info()
            return self._json(200, {"ok": True, "token": tok, "id": rec["id"], "label": rec["label"],
                                    "mcp": {"url": f"http://{local_ip()}:{MCP_PORT}/mcp"}})
        if path == "/mcp":
            if not self._auth():
                return
            doc = self._body(4 << 20)
            msgs = doc if isinstance(doc, list) else [doc]
            out = []
            for m in msgs:
                if not isinstance(m, dict):
                    continue
                r = mcp_handle(m)
                if r is not None:
                    out.append(r)
            if not out:
                return self._send(202, "application/json", b"")
            return self._json(200, out if isinstance(doc, list) else out[0])
        if path.startswith("/api/v1/"):
            if not self._auth():
                return
        if path == "/api/v1/exec":
            doc = self._body()
            code, body = exec_json(doc.get("cmd", ""), doc.get("timeout_s"))
            return self._json(code, body)
        if path == "/api/v1/apps":
            doc = self._body()
            code, body = apps_launch(doc.get("id", ""))
            return self._json(code, body)
        if path == "/api/v1/tasks":
            doc = self._body()
            code, body = task_new(doc.get("prompt", ""), doc.get("kind", "browser"))
            return self._json(code, body)
        return self._err(404, "NOT_FOUND", "没有这个路径")

    # ---- DELETE ----
    def do_DELETE(self):
        global last_hit
        last_hit = time.time()
        path, qs = self._q()
        m = re.fullmatch(r"/api/v1/tokens/([A-Za-z0-9_-]+)", path)
        if not m:
            if path == "/mcp":
                return self._send(204, "application/json", b"")
            return self._err(404, "NOT_FOUND", "没有这个路径")
        if not self._auth():
            return
        tid = m.group(1)
        ok = revoke_token(tid)
        d = load_tokens()
        if not any(t.get("label") == "screen" for t in d.get("tokens", [])):
            try:
                os.remove(MCP_FILE)
            except Exception:  # noqa: BLE001
                pass
        return self._json(200 if ok else 404, {"ok": ok, "id": tid} if ok else err("NOT_FOUND", "没有这个 token"))


def idle_watchdog(httpd):
    while True:
        time.sleep(5)
        if time.time() - last_hit > IDLE_EXIT:
            httpd.shutdown()
            return


def main():
    # systemd socket 激活：监听套接字以 fd 3 传进来。
    # 必须先确认 fd 3 真的是「在监听」的 socket —— 调试时 fd 3 可能被别的 fd 占着，
    # 直接 socket.socket(fileno=3) 会成功但服务其实没在听任何端口（踩过一次）。
    sock = None
    try:
        cand = socket.socket(fileno=3)
        if cand.getsockopt(socket.SOL_SOCKET, socket.SO_ACCEPTCONN) == 1:
            sock = cand
        else:
            cand.close()
    except OSError:
        sock = None
    if sock is None:
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind(("0.0.0.0", MCP_PORT))
    sock.settimeout(None)
    # bind_and_activate=False 时 TCPServer 不会帮你 listen()：systemd 传来的 fd 已经是 LISTEN，
    # 而调试分支自己 bind 的还没 listen —— 这里补上，否则进程活着但没有任何监听端口（踩过）。
    if sock.getsockopt(socket.SOL_SOCKET, socket.SO_ACCEPTCONN) != 1:
        sock.listen(16)
    httpd = http.server.ThreadingHTTPServer(("0.0.0.0", 0), Handler, bind_and_activate=False)
    httpd.socket = sock
    threading.Thread(target=idle_watchdog, args=(httpd,), daemon=True).start()
    try:
        info = write_mcp_info()
        sys.stderr.write("ai-remote v2 up: mcp %s (idle exit %ss)\n" % (info["url"], IDLE_EXIT))
    except Exception as e:  # noqa: BLE001
        sys.stderr.write("ai-remote v2 up (mcp info 生成失败: %s)\n" % e)
    httpd.serve_forever()
    sys.stderr.write("ai-remote idle exit\n")


if __name__ == "__main__":
    main()
