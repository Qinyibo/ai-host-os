#!/usr/bin/env bash
# L0 自测：宿主上直接跑 ai-remote v2（不经过 systemd socket），验证 REST + MCP + token
set -uo pipefail
PY=/usr/bin/python3
SRV=/mnt/d/AI-Host-OS/os-image/lib/ai-remote.py
PORT=18080
mkdir -p /run/ai-host
# 伪造配对码（真机上由 ai-fused 生成）
python3 - <<'PY'
import json, time
json.dump({"code": "123456", "expires": int(time.time()) + 600}, open("/run/ai-host/pair.json", "w"))
PY
pkill -f "ai-remote.py" 2>/dev/null
sleep 1
echo "=== 启动服务 ==="
AI_REMOTE_TEST=1 $PY - <<'PY' &
import os, sys
sys.argv = ["ai-remote.py"]
try:
    os.close(3)          # 关掉 fd 3，强制走「自己 bind」的调试分支；否则会包住一个随便的 fd
except OSError:
    pass
src = open("/mnt/d/AI-Host-OS/os-image/lib/ai-remote.py").read()
src = src.replace('sock.bind(("0.0.0.0", MCP_PORT))', 'sock.bind(("127.0.0.1", 18080))')
exec(compile(src, "ai-remote.py", "exec"), {"__name__": "__main__"})
PY
sleep 2
echo "=== 1) 无 token 访问 /api/v1/state（应 401）==="
curl -s -o /tmp/t1.json -w 'http=%{http_code}\n' http://127.0.0.1:18080/api/v1/state; cat /tmp/t1.json; echo
echo "=== 2) 配对码换 token ==="
TOK=$(curl -s -X POST -H 'Content-Type: application/json' -d '{"code":"123456","label":"selftest"}' \
  http://127.0.0.1:18080/api/v1/pair | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("token",""))')
echo "token=${TOK:0:12}…（长度 ${#TOK}）"
echo "=== 3) /api/v1/state ==="
curl -s -H "Authorization: Bearer $TOK" http://127.0.0.1:18080/api/v1/state | head -c 400; echo
echo "=== 4) /api/v1/exec ==="
curl -s -X POST -H "Authorization: Bearer $TOK" -H 'Content-Type: application/json' \
  -d '{"cmd":"uname -r; echo L0-OK","timeout_s":10}' http://127.0.0.1:18080/api/v1/exec; echo
echo "=== 5) MCP initialize ==="
curl -s -X POST -H "Authorization: Bearer $TOK" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"selftest","version":"0"}}}' \
  http://127.0.0.1:18080/mcp; echo
echo "=== 6) MCP tools/list（工具名）==="
curl -s -X POST -H "Authorization: Bearer $TOK" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' http://127.0.0.1:18080/mcp \
  | python3 -c 'import json,sys; d=json.load(sys.stdin); print([t["name"] for t in d["result"]["tools"]])'
echo "=== 7) MCP tools/call exec ==="
curl -s -X POST -H "Authorization: Bearer $TOK" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"exec","arguments":{"cmd":"echo MCP-EXEC-OK; id -un"}}}' \
  http://127.0.0.1:18080/mcp | head -c 400; echo
echo "=== 8) openapi.json（paths）==="
curl -s http://127.0.0.1:18080/api/openapi.json | python3 -c 'import json,sys; d=json.load(sys.stdin); print(sorted(d["paths"].keys()))'
echo "=== 9) 错误路径（应 404 + error 信封）==="
curl -s -o /tmp/t9.json -w 'http=%{http_code}\n' -H "Authorization: Bearer $TOK" http://127.0.0.1:18080/api/v1/nope; cat /tmp/t9.json; echo
echo "=== 10) 撤销 token 后再用（应 401）==="
TID=$(curl -s -H "Authorization: Bearer $TOK" http://127.0.0.1:18080/api/v1/tokens | python3 -c 'import json,sys; d=json.load(sys.stdin); print([t["id"] for t in d["tokens"] if t["label"]=="selftest"][0])')
curl -s -X DELETE -H "Authorization: Bearer $TOK" http://127.0.0.1:18080/api/v1/tokens/$TID; echo
curl -s -o /tmp/t10.json -w 'http=%{http_code}\n' -H "Authorization: Bearer $TOK" http://127.0.0.1:18080/api/v1/state; cat /tmp/t10.json; echo
echo "=== 11) mcp.json（屏幕那行，token 打码）==="
python3 - <<'PY'
import json
d = json.load(open("/run/ai-host/mcp.json"))
print("url:", d["url"])
print("line:", d["line"][:28] + "…" + d["line"][-6:])
print("qr_svg 长度:", len(d.get("qr_svg", "")))
PY
pkill -f "ai-remote.py" 2>/dev/null
rm -f /run/ai-host/pair.json
echo "=== 完成 ==="
