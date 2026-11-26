#!/usr/bin/env bash
# ime-probe-wayland.sh —— Q3b 第四刀（20 分钟上限）：判定问题在 Chromium 构建还是 IME 栈
#
# 顺序：
#   ① ps 里 chrome 的完整参数（必须有显式 --ozone-platform=wayland 与 --enable-wayland-ime）
#   ② WAYLAND_DEBUG=1 起 Chromium，grep `zwp_text_input`：没有 = 客户端根本没建 IME 对象
#   ③ 对照：原生 Wayland 客户端 foot 里打字（foot 是 native text-input-v3 客户端），
#      出汉字 → fcitx5 这套栈是活的 → 锅在浏览器构建
#
# 用法: bash tools/qemu-ci/ime-probe-wayland.sh
set -uo pipefail
source "$(dirname "$0")/lib.sh"

STAMP="$(date +%Y%m%d-%H%M%S)"
STATE="$WORK/run/ime-wl"
OUT="$REPO/out/ime-wl-$STAMP"
IMG="${DEMO_IMG:-$IMAGES/ai-host-os-demo.img}"
KEY="$WORK/hot/id_ed25519"
PORT="${IME_SSH_PORT:-2227}"
QMP="$STATE/qmp.sock"
mkdir -p "$STATE" "$OUT"

SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
ssh_run() { local c="$1" o; for _ in 1 2 3; do o=$($SSH "$c" 2>&1) && { printf '%s\n' "$o"; return 0; }; sleep 1; done; printf '%s\n' "$o"; return 1; }
scp_put() { for _ in 1 2 3; do $SCP "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
cjk() { python3 - "$1" <<'PY'
import sys
v = sys.argv[1] if len(sys.argv) > 1 else ""
c = [x for x in v if "\u4e00" <= x <= "\u9fff"]
print(f"    值={v!r} CJK={len(c)} {''.join(c)}")
sys.exit(0 if c else 1)
PY
}

cleanup() { local rc=${1:-$?}; trap - EXIT INT TERM; pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null; log "退出清理：VM 已停止"; exit "$rc"; }
trap cleanup EXIT
trap 'cleanup 130' INT

log "启动 VM（ssh $PORT）"
rm -f "$STATE/disk.qcow2" "$QMP" "$STATE/serial.log"
cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
setsid nohup qemu-system-x86_64 -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
  -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 \
  -vga none -device virtio-gpu-pci -device virtio-rng-pci \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22" -device virtio-net-pci,netdev=n0 \
  -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
  -qmp "unix:$QMP,server=on,wait=off" -display none -no-reboot 9>&- >"$STATE/qemu.out" 2>&1 &
for _ in $(seq 1 180); do $SSH true 2>/dev/null && break; sleep 1; done
$SSH true 2>/dev/null || die "VM 未就绪"
log "VM 就绪，等 kiosk（sway + Chromium app 窗口）"
ssh_run 'for i in $(seq 1 90); do pgrep -x sway >/dev/null 2>&1 && pgrep -f "chrome .*--app=" >/dev/null 2>&1 && break; sleep 1; done; echo sway=$(pgrep -xc sway) chrome=$(pgrep -fc "chrome .*--app=")' | sed 's/^/  /'

for f in ime-setup.sh ime-launch.sh ime-native.sh ime-test.html; do scp_put "$QCI/$f" "root@127.0.0.1:/tmp/$f"; done
ssh_run 'chmod 755 /tmp/ime-setup.sh /tmp/ime-launch.sh /tmp/ime-native.sh; cp /tmp/ime-test.html /tmp/ime.html' >/dev/null 2>&1

# ---- ① kiosk 里 chrome 的完整参数 ----
log "① ps 里 chrome 的完整启动参数（看有没有显式 --ozone-platform=wayland）"
ssh_run 'pgrep -af "chrome-linux/chrome " | grep -v -- "--type=" | head -3' | tee "$OUT/01-ps.txt" | sed 's/^/  /'

# ---- fcitx5（写死 profile + session dbus）----
log "fcitx5 状态（写死 profile）"
ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/ime-setup.sh"' | tee "$OUT/02-fcitx.txt" | grep -E '^(HOME|im=|im_after_open|state|fcitx5_procs)' | sed 's/^/  /'

# ---- ② WAYLAND_DEBUG=1 的 Chromium ----
log "② WAYLAND_DEBUG=1 起 Chromium（--enable-wayland-ime），看它有没有建 zwp_text_input"
ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/ime-launch.sh 9337"' | sed 's/^/  /'
ssh_run 'echo "wd.log 字节数: $(stat -c%s /tmp/wd.log 2>/dev/null || echo 0)"; echo "zwp_text_input 命中: $(grep -c zwp_text_input /tmp/wd.log 2>/dev/null || echo 0)"; echo "zwp_input_method 命中: $(grep -c zwp_input_method /tmp/wd.log 2>/dev/null || echo 0)"; echo "--- 命中的前 10 行 ---"; grep -E "zwp_text_input|zwp_input_method" /tmp/wd.log 2>/dev/null | head -10; echo "--- registry 里登记过的接口（前 30）---"; grep -oE "interface: [a-zA-Z0-9_]+" /tmp/wd.log 2>/dev/null | sort -u | head -30' | tee "$OUT/03-wayland-debug.txt" | sed 's/^/  /'

# ---- ③ 原生客户端 foot 对照 ----
log "③ 对照：foot（native text-input-v3 客户端）里打 nihao"
ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/ime-native.sh"' | sed 's/^/  /'
sleep 1
python3 "$QCI/qmp-keys.py" "$QMP" "nihao" >/dev/null 2>&1
sleep 2
python3 "$QCI/qmp-keys.py" "$QMP" " " >/dev/null 2>&1
sleep 1
python3 "$QCI/qmp-keys.py" "$QMP" "ret" >/dev/null 2>&1
sleep 2
NATIVE=$(ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/ime-native.sh read"' | tr -d '\r')
printf '%s' "$NATIVE" > "$OUT/04-native-foot.txt"
log "  foot 里打出来的内容：[$NATIVE]"
if cjk "$NATIVE"; then RESULT="NATIVE_OK"; else RESULT="NATIVE_FAIL"; fi

{
  echo "① chrome 参数: $(head -1 "$OUT/01-ps.txt")"
  echo "② WAYLAND_DEBUG: $(grep -c zwp_text_input "$OUT/03-wayland-debug.txt" 2>/dev/null || echo 0) 行提及 zwp_text_input（0 = 客户端没建对象）"
  echo "③ 原生 foot 打出: [$NATIVE] → $RESULT"
} | tee "$OUT/SUMMARY.txt" | sed 's/^/  /'
log "产物：$OUT"
[ "$RESULT" = "NATIVE_OK" ] && exit 0 || exit 1
