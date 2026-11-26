#!/usr/bin/env bash
# mcp-serve.sh —— 起一台「外部可连」的 VM，留给用户/Chief 从 Windows 当客户端验 MCP
#
# 关键点（Chief 2026-11-26 22:30 指定）：
#   * 8080 不能只绑在 guest 里 → QEMU 加 hostfwd tcp:127.0.0.1:8088-:8080；
#   * token 是长期 API token（配对码只用来换它），落盘 /srv/ai-host-os/run/mcp-token.txt；
#   * 起好后**不关 VM**，至少留 30 分钟。停止用本脚本打印的那条命令。
#
# 用法：bash tools/qemu-ci/mcp-serve.sh
#   SSH_PORT=2240  MCP_HOST_PORT=8088  IME_... 不适用
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STAMP="$(date +%Y%m%d-%H%M%S)"
STATE="$WORK/run/mcp-serve"; OUT="$WORK/run/mcp-serve-$STAMP"
IMG="${DEMO_IMG:-$IMAGES/ai-host-os-demo.img}"
KEY="$WORK/hot/id_ed25519"
SSH_PORT="${SSH_PORT:-2240}"
MCP_HOST_PORT="${MCP_HOST_PORT:-8088}"
TOKFILE="$WORK/run/mcp-token.txt"
QMP="$STATE/qmp.sock"
mkdir -p "$STATE" "$OUT" "$WORK/run"

SSH="ssh -i $KEY -p $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
ssh_run() { local c="$1" o; for _ in 1 2 3; do o=$($SSH "$c" 2>&1) && { printf '%s\n' "$o"; return 0; }; sleep 1; done; printf '%s\n' "$o"; return 1; }

# 端口占用自检：宿主机侧 ssh 端口与 MCP 端口都必须空着
for p in "$SSH_PORT" "$MCP_HOST_PORT"; do
  if ss -lnt 2>/dev/null | grep -q ":${p} "; then
    die "端口 $p 已被占用，换 SSH_PORT=/MCP_HOST_PORT= 再跑"
  fi
done

log "启动 VM：ssh=$SSH_PORT mcp=127.0.0.1:$MCP_HOST_PORT → guest:8080"
rm -f "$STATE/disk.qcow2" "$QMP"
cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
setsid nohup qemu-system-x86_64 -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
  -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 -vga none -device virtio-gpu-pci \
  -device virtio-rng-pci \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22,hostfwd=tcp:127.0.0.1:${MCP_HOST_PORT}-:8080" \
  -device virtio-net-pci,netdev=n0 -chardev "file,id=ser0,path=$STATE/serial.log" \
  -serial chardev:ser0 -qmp "unix:$QMP,server=on,wait=off" -display none -no-reboot 9>&- >"$STATE/qemu.out" 2>&1 &
QPID=$!
echo "$QPID" > "$STATE/qemu.pid"
log "qemu pid=$QPID"

for _ in $(seq 1 180); do $SSH true 2>/dev/null && break; sleep 1; done
$SSH true 2>/dev/null || die "VM 未就绪（看 $STATE/serial.log）"
log "SSH 就绪"

# 等 remote 的 socket 起来（socket 单元在开机时监听 8080）
for _ in $(seq 1 90); do
  st=$(ssh_run 'ss -lnt 2>/dev/null | grep -c "0.0.0.0:8080"' || true)
  [ "${st:-0}" -ge 1 ] && break
  sleep 1
done
ssh_run 'systemctl is-active ai-remote.socket 2>&1; ss -lnt | grep 8080 | head -2' | sed 's/^/  /'

# 取配对码（5 分钟有效）。注意：pair.json 是**按需生成**的——ai-fused 的 /api/pair
# 被调用时才写，直接从文件读在刚开机时是空的。所以先从 guest 内触发一次（要 X-Ai-Token）。
code=""
for i in 1 2 3; do
  pj=$(ssh_run 'P=$(cat /run/ai-host/ui.port 2>/dev/null); T=$(cat /run/ai-host/ui.token 2>/dev/null); curl -s -m 5 -H "X-Ai-Token: $T" "http://127.0.0.1:$P/api/pair" 2>/dev/null' || true)
  code=$(printf '%s' "$pj" | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
    print(d.get("code") or "")
except Exception:
    print("")' 2>/dev/null)
  exp=$(printf '%s' "$pj" | python3 -c 'import json,sys,time
try:
    d=json.load(sys.stdin)
    print(int(d.get("expires",0)-time.time()))
except Exception:
    print(-1)' 2>/dev/null)
  [ -n "$code" ] && [ "${exp:-0}" -gt 60 ] && break
  log "配对码拿不到或即将过期（剩余 ${exp}s），重试"
  sleep 3
done
[ -n "$code" ] || die "拿不到配对码"

log "用配对码换长期 token（label=chief-windows）"
PAIR_JSON=$(curl -s -m 10 -X POST "http://127.0.0.1:${MCP_HOST_PORT}/api/v1/pair" \
  -H 'Content-Type: application/json' \
  -d "$(python3 -c 'import json,sys; print(json.dumps({"code":sys.argv[1],"label":"chief-windows"}))' "$code")")
echo "  pair: $PAIR_JSON"
TOKEN=$(printf '%s' "$PAIR_JSON" | python3 -c 'import json,sys
try:
    print(json.load(sys.stdin).get("token") or "")
except Exception:
    print("")' 2>/dev/null)
[ -n "$TOKEN" ] || die "换 token 失败：$PAIR_JSON"

mcp_call() {
  curl -s -m 30 -X POST "http://127.0.0.1:${MCP_HOST_PORT}/mcp" \
    -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d "$1"
}

log "① self-check：/mcp tools/list"
mcp_call '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"serve-selfcheck","version":"0"}}}' > "$OUT/01-initialize.json"
mcp_call '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | tee "$OUT/02-tools-list.json" | python3 -c 'import json,sys
d=json.load(sys.stdin)
ts=d.get("result",{}).get("tools",[])
print("  tools:", ", ".join(t["name"] for t in ts))'

log "② self-check：/api/v1/exec"
curl -s -m 30 -X POST "http://127.0.0.1:${MCP_HOST_PORT}/api/v1/exec" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"cmd":"uname -a && cat /etc/ai-host-version 2>/dev/null | head -1","timeout_s":10}' | tee "$OUT/03-exec.json"
echo

log "③ self-check：/api/v1/screenshot"
curl -s -m 30 "http://127.0.0.1:${MCP_HOST_PORT}/api/v1/screenshot" \
  -H "Authorization: Bearer $TOKEN" -o "$OUT/04-screen.png"
file "$OUT/04-screen.png" | sed 's/^/  /'

WSLIP=$(hostname -I 2>/dev/null | awk '{print $1}')
{
  echo "# AI Host OS · MCP 接入信息（$(date '+%Y-%m-%d %H:%M:%S %Z')）"
  echo "MCP_URL=http://127.0.0.1:${MCP_HOST_PORT}/mcp"
  echo "MCP_URL_ALT=http://${WSLIP:-<wsl-ip>}:${MCP_HOST_PORT}/mcp   # 若 Windows 侧 127.0.0.1 不通再用这条"
  echo "REST_BASE=http://127.0.0.1:${MCP_HOST_PORT}/api/v1"
  echo "TOKEN=${TOKEN}"
  echo "AUTH_HEADER=Authorization: Bearer ${TOKEN}"
  echo "PAIR_CODE=${code}   # 5 分钟有效，只用来换 token"
  echo "SSH=ssh -i /srv/ai-host-os/hot/id_ed25519 -p ${SSH_PORT} root@127.0.0.1  # 仅 WSL 侧"
  echo "QEMU_PID=${QPID}"
  echo "STATE_DIR=${STATE}"
  echo "STOP=bash -c 'kill \$(cat ${STATE}/qemu.pid)'"
  echo "RUN_ID=${STAMP}"
} > "$TOKFILE"
chmod 600 "$TOKFILE"

log "已写 $TOKFILE（含 MCP URL / token / 配对码 / 停止命令）"
log "自检产物：$OUT"
echo
echo "==================== 给外部客户端 ===================="
grep -E '^(MCP_URL=|MCP_URL_ALT=|TOKEN=|PAIR_CODE=|STOP=)' "$TOKFILE"
echo "======================================================"
echo "VM 会一直跑（不设 trap）。停止： bash -c 'kill \$(cat $STATE/qemu.pid)'"
