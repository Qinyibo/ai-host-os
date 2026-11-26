#!/usr/bin/env bash
# 看板语义断言的单点验证：起 VM → 注回 HEAD kiosk → 按 b 切看板 → CDP 读 DOM 状态
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/boardchk"
KEY="$WORK/hot/id_ed25519"
PORT=2228
IMG="$IMAGES/ai-host-os-demo.img"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"
mkdir -p "$STATE"
pkill -f "qemu-system-x86_64.*run/boardchk/disk" 2>/dev/null
sleep 1
rm -f "$STATE/disk.qcow2" "$STATE/serial.log" "$QMP"
cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
setsid nohup qemu-system-x86_64 -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
  -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 \
  -vga none -device virtio-gpu-pci -device virtio-rng-pci \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22" -device virtio-net-pci,netdev=n0 \
  -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
  -qmp "unix:$QMP,server=on,wait=off" -display none -no-reboot >"$STATE/qemu.out" 2>&1 &
for _ in $(seq 1 240); do $SSH true 2>/dev/null && break; sleep 1; done
$SSH true 2>/dev/null || die "VM 未就绪"

# 注回 HEAD 版 kiosk（并行会话的半成品桌面层会起不来）
T=$(mktemp -d)
git -C "$REPO" show HEAD:os-image/bin/ai-shell-kiosk.sh >"$T/kiosk.sh"
git -C "$REPO" show HEAD:os-image/bin/ai-shell-window.sh >"$T/window.sh"
# window.sh 里补回 CDP 端口（HEAD 版没有；看板断言要靠它读 DOM）
sed -i 's#--app="http://127.0.0.1:${PORT}/?desktop=1" \\#--app="http://127.0.0.1:${PORT}/?desktop=1" \\\n  --remote-debugging-port=9333 \\#' "$T/window.sh"
$SCP "$T/kiosk.sh" root@127.0.0.1:/usr/local/lib/ai-host/ai-shell-kiosk.sh
$SCP "$T/window.sh" root@127.0.0.1:/usr/local/lib/ai-host/ai-shell-window.sh
$SCP "$QCI/cdp-eval.mjs" "$QCI/board-assert.js" "$QCI/cdp-key.mjs" root@127.0.0.1:/tmp/
rm -rf "$T"
$SSH 'chmod 755 /usr/local/lib/ai-host/ai-shell-kiosk.sh /usr/local/lib/ai-host/ai-shell-window.sh; systemctl restart ai-shell-kiosk' >/dev/null 2>&1
for _ in $(seq 1 90); do $SSH 'pgrep -x sway >/dev/null' 2>/dev/null && break; sleep 1; done
sleep 12

echo "=== 按 b 之前的 DOM 状态 ==="
$SSH '/opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/board-assert.js' 2>&1 | head -3
echo "=== 按 b 切到看板（走 CDP 键盘事件，比 QMP 灌键可靠；只按一次，按两次会切回来）==="
$SSH '/opt/node/bin/node /tmp/cdp-key.mjs 9333 b' 2>&1 | head -3
sleep 3
echo "=== 看板态 DOM 状态（语义断言输入）==="
BOARD=$($SSH '/opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/board-assert.js' 2>&1)
echo "$BOARD"
echo "=== 断言 ==="
printf '%s\n' "$BOARD" > /tmp/board-dom.json
python3 - /tmp/board-dom.json <<'PY'
import json, sys
raw = open(sys.argv[1]).read().strip()
try:
    d = json.loads(raw)
except Exception as e:
    print(f"FAIL 解析失败 {e}: {raw[:200]}"); sys.exit(1)
fails = []
if d.get("board_on") is not True: fails.append("body 无 board-on")
if not d.get("ambient_shown"): fails.append("#ambient 仍 hidden")
for k in ("desk", "startmenu", "bar"):
    if d.get(k) != "hidden": fails.append(f"{k}={d.get(k)}")
if d.get("num") != "0": fails.append(f"num={d.get('num')!r}")
if d.get("label") != "运行中": fails.append(f"label={d.get('label')!r}")
print("PASS 三条语义断言全过" if not fails else "FAIL " + "；".join(fails))
sys.exit(0 if not fails else 1)
PY
echo "=== 回桌面 ==="
$SSH '/opt/node/bin/node /tmp/cdp-key.mjs 9333 b' 2>&1 | head -2
sleep 2
pkill -f "qemu-system-x86_64.*run/boardchk/disk" 2>/dev/null
echo "VM 已停"
