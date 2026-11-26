#!/usr/bin/env bash
# remote-v2-verify.sh —— 远程 v2 + MCP 的一轮验收（一台 VM，从宿主当客户端连进去）
#
# Chief 的验收口径：
#   一次 exec 拿到真实输出 / 一次 screenshot 拿到 PNG / 一次 /mcp 的 tools/list 返回工具清单，
#   三个原始回显都要落盘。
#
# 说明：QEMU 用 hostfwd 把 guest 的 8080 映射到宿主 127.0.0.1:8080，
#       所以「宿主」在这里就是一台通过 HTTP 连进来的客户端（和 Chief 那台机器同一种连接方式）。
set -uo pipefail
source "$(dirname "$0")/lib.sh"

STATE="$WORK/run/remote2"
OUT="$REPO/docs/evidence/remote"
KEY="$WORK/hot/id_ed25519"
PORT="${REMOTE_SSH_PORT:-2224}"
HTTP_PORT="${REMOTE_HTTP_PORT:-8080}"
IMG="$IMAGES/ai-host-os-demo.img"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o LogLevel=ERROR root@127.0.0.1"
mkdir -p "$STATE" "$OUT"
B="http://127.0.0.1:$HTTP_PORT"

pkill -f "qemu-system-x86_64.*run/remote2/disk" 2>/dev/null
sleep 1
ss -ltnH "sport = :$PORT" | grep -q . && die "ssh 端口 $PORT 被占用"
ss -ltnH "sport = :$HTTP_PORT" | grep -q . && die "HTTP 端口 $HTTP_PORT 被占用"
rm -f "$STATE/disk.qcow2" "$STATE/serial.log"
cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
log "启动 VM（ssh $PORT / http $HTTP_PORT）"
setsid nohup qemu-system-x86_64 \
  -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
  -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 \
  -vga none -device virtio-gpu-pci -device virtio-rng-pci \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22,hostfwd=tcp:127.0.0.1:${HTTP_PORT}-:8080" \
  -device virtio-net-pci,netdev=n0 \
  -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
  -display none -no-reboot >"$STATE/qemu.out" 2>&1 &
for _ in $(seq 1 240); do $SSH true 2>/dev/null && break; sleep 1; done
$SSH true 2>/dev/null || die "VM 未就绪，见 $STATE/serial.log"
log "VM 就绪"

# ---- 前置：ai-remote 是被 socket 激活的，先确认 8080 在听 ----
for _ in $(seq 1 30); do $SSH 'ss -ltnH "sport = :8080"' 2>/dev/null | grep -q . && break; sleep 1; done
$SSH 'ss -ltnH "sport = :8080" | head -2' | sed 's/^/  /'
# socket 激活：第一次连上才会真的把服务拉起来（并生成 /run/ai-host/mcp.json）。
# 所以先打一发 openapi 把服务唤醒，再去读「屏幕上那一行」。
curl -s -o /dev/null -m 10 "$B/api/openapi.json"
for _ in $(seq 1 20); do $SSH '[ -s /run/ai-host/mcp.json ]' 2>/dev/null && break; sleep 0.5; done

# ---- ① 屏幕那行：MCP 地址 + token + 二维码（guest 内 mcp.json，模拟「屏幕上看到的」）----
log "① 屏幕上的 MCP 接入行"
$SSH 'sleep 2; python3 - <<PY
import json
d=json.load(open("/run/ai-host/mcp.json"))
print("LINE", d["line"])
print("QR_SVG_LEN", len(d.get("qr_svg","")))
open("/tmp/screen_token","w").write(d["token"])
PY' 2>&1 | tee "$OUT/screen-line.txt" | sed 's/token: .*/token: ai_***（打码）/'
SCREEN_TOKEN=$($SSH 'cat /tmp/screen_token' | tr -d '\n')

# ---- ② 用屏幕上的 token 直接当客户端（不需要配对码）----
log "② GET /api/v1/state（Bearer 屏幕 token）"
curl -s -H "Authorization: Bearer $SCREEN_TOKEN" "$B/api/v1/state" | tee "$OUT/state.json" | head -c 400; echo

# ---- ③ exec：真实输出 ----
log "③ POST /api/v1/exec —— 一次真实命令"
curl -s -X POST -H "Authorization: Bearer $SCREEN_TOKEN" -H 'Content-Type: application/json' \
  -d '{"cmd":"uname -srm; id -un; free -m | head -2; df -h / | tail -1","timeout_s":15}' \
  "$B/api/v1/exec" | tee "$OUT/exec.json"; echo

# ---- ④ screenshot：真 PNG（先等桌面 shell 起来，否则拍到的只是开机那屏纸色）----
# 注意：2026-11-26 18:00 起有并行会话在同一仓库改桌面分层（ai-desktop / ai-panel.sh / 「三层结构」），
# 那是半成品，镜像里起不来，桌面会退化成纯纸色。为了拿到「桌面 shell 真在跑」的证据，
# 这里把 HEAD（4db06b1）里已验证过的 kiosk 脚本注回去；并行会话完成后删掉这段即可。
log "④ 注入 HEAD 版 kiosk 脚本（绕开并行会话的半成品桌面层）"
K_TMP=$(mktemp -d)
git -C "$REPO" show HEAD:os-image/bin/ai-shell-kiosk.sh >"$K_TMP/kiosk.sh" 2>/dev/null || true
git -C "$REPO" show HEAD:os-image/bin/ai-shell-window.sh >"$K_TMP/window.sh" 2>/dev/null || true
if [ -s "$K_TMP/kiosk.sh" ] && [ -s "$K_TMP/window.sh" ]; then
  scp -q -i "$KEY" -P "$PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    "$K_TMP/kiosk.sh" root@127.0.0.1:/usr/local/lib/ai-host/ai-shell-kiosk.sh
  scp -q -i "$KEY" -P "$PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    "$K_TMP/window.sh" root@127.0.0.1:/usr/local/lib/ai-host/ai-shell-window.sh
  $SSH 'chmod 755 /usr/local/lib/ai-host/ai-shell-kiosk.sh /usr/local/lib/ai-host/ai-shell-window.sh; systemctl restart ai-shell-kiosk' >/dev/null 2>&1
  echo "  已注回 HEAD 版 kiosk（并行会话完成后可删除这一步）"
fi
rm -rf "$K_TMP"
for _ in $(seq 1 90); do
  $SSH 'systemctl is-active ai-shell-kiosk 2>/dev/null | grep -q ^active && pgrep -x sway >/dev/null' 2>/dev/null && break
  sleep 1
done
sleep 6
# 首帧可能还没画完（拍到的会是整屏纸色）：最多重试 12 次，直到画面有真实内容
for i in $(seq 1 12); do
  curl -s -H "Authorization: Bearer $SCREEN_TOKEN" -o "$OUT/screenshot.png" -w 'http=%{http_code} bytes=%{size_download}\n' \
    "$B/api/v1/screenshot"
  D=$(python3 "$QCI/pixel-stats.py" "$OUT/screenshot.png" 2>/dev/null | sed -n 's/.* distinct= *\([0-9]*\).*/\1/p')
  echo "  第 $i 次截图 distinct=${D:-?}"
  [ "${D:-0}" -gt 2000 ] && break
  sleep 5
done
file "$OUT/screenshot.png"
python3 "$QCI/pixel-stats.py" "$OUT/screenshot.png"

# ---- ⑤ MCP：initialize + tools/list（原始回显）----
log "⑤ POST /mcp initialize"
curl -s -X POST -H "Authorization: Bearer $SCREEN_TOKEN" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"chief-machine","version":"1.0"}}}' \
  "$B/mcp" | tee "$OUT/mcp-initialize.json"; echo
log "⑤ POST /mcp tools/list"
curl -s -X POST -H "Authorization: Bearer $SCREEN_TOKEN" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' "$B/mcp" | tee "$OUT/mcp-tools-list.json" | python3 -c 'import json,sys;d=json.load(sys.stdin);print("工具:",[t["name"] for t in d["result"]["tools"]])'

# ---- ⑥ MCP tools/call：exec + screenshot ----
log "⑥ POST /mcp tools/call exec"
curl -s -X POST -H "Authorization: Bearer $SCREEN_TOKEN" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"exec","arguments":{"cmd":"uptime; cat /proc/uptime"}}}' \
  "$B/mcp" | tee "$OUT/mcp-exec.json" | head -c 400; echo
log "⑥ POST /mcp tools/call screenshot（返回 image 内容，长度只报不打印）"
curl -s -X POST -H "Authorization: Bearer $SCREEN_TOKEN" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"screenshot","arguments":{}}}' \
  "$B/mcp" | python3 -c 'import json,sys;d=json.load(sys.stdin);c=d["result"]["content"][0];print("type=",c["type"],"mime=",c.get("mimeType"),"b64_len=",len(c.get("data","")))' | tee "$OUT/mcp-screenshot.txt"

# ---- ⑦ 认证：无 token 必须 401；配对码换 token 也能用 ----
log "⑦ 无 token → 401"
curl -s -o "$OUT/noauth.json" -w 'http=%{http_code}\n' "$B/api/v1/state"; cat "$OUT/noauth.json"; echo
log "⑦ 配对码 → 换第二个 token（多客户端）"
CODE=$($SSH 'python3 -c "import json;print(json.load(open(\"/run/ai-host/pair.json\"))[\"code\"])"')
TOK2=$(curl -s -X POST -H 'Content-Type: application/json' -d "{\"code\":\"$CODE\",\"label\":\"chief-machine\"}" "$B/api/v1/pair" \
  | tee "$OUT/pair.json" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("token",""))')
echo "  第二个 token 长度 ${#TOK2}；用它取 state："
curl -s -o /dev/null -w '  http=%{http_code}\n' -H "Authorization: Bearer $TOK2" "$B/api/v1/state"
curl -s -H "Authorization: Bearer $TOK2" "$B/api/v1/tokens" | tee "$OUT/tokens.json"; echo

# ---- ⑧ openapi ----
log "⑧ GET /api/openapi.json"
curl -s "$B/api/openapi.json" -o "$OUT/openapi.json" -w 'http=%{http_code} bytes=%{size_download}\n'
python3 -c 'import json;d=json.load(open("/mnt/d/AI-Host-OS/docs/evidence/remote/openapi.json"));print("paths:",len(d["paths"]))'

log "产物：$OUT"
ls -1 "$OUT"
pkill -f "qemu-system-x86_64.*run/remote2/disk" 2>/dev/null
echo "VM 已停"
