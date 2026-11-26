#!/usr/bin/env bash
# ime-probe-wl3.sh —— 决定性一枪：**真的把焦点放进输入框**，再看 Chromium 有没有 get_text_input
#   （上一轮漏传 focus-input.js，输入框可能压根没焦点 → 0 次 get_text_input 不能下结论）
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STAMP="$(date +%Y%m%d-%H%M%S)"; STATE="$WORK/run/ime-wl3"; OUT="$REPO/out/ime-wl3-$STAMP"
IMG="${DEMO_IMG:-$IMAGES/ai-host-os-demo.img}"; KEY="$WORK/hot/id_ed25519"; PORT="${IME_SSH_PORT:-2229}"
QMP="$STATE/qmp.sock"; mkdir -p "$STATE" "$OUT"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
ssh_run() { local c="$1" o; for _ in 1 2 3; do o=$($SSH "$c" 2>&1) && { printf '%s\n' "$o"; return 0; }; sleep 1; done; printf '%s\n' "$o"; return 1; }
cleanup() { local rc=${1:-$?}; trap - EXIT INT TERM; pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null; exit "$rc"; }
trap cleanup EXIT

rm -f "$STATE/disk.qcow2" "$QMP"; cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
setsid nohup qemu-system-x86_64 -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
  -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 -vga none -device virtio-gpu-pci \
  -device virtio-rng-pci -device qemu-xhci -device usb-tablet,id=tablet0 \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22" -device virtio-net-pci,netdev=n0 \
  -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
  -qmp "unix:$QMP,server=on,wait=off" -display none -no-reboot 9>&- >"$STATE/qemu.out" 2>&1 &
for _ in $(seq 1 180); do $SSH true 2>/dev/null && break; sleep 1; done
$SSH true 2>/dev/null || die "VM 未就绪"
ssh_run 'for i in $(seq 1 90); do pgrep -x sway >/dev/null 2>&1 && pgrep -f "chrome .*--app=" >/dev/null 2>&1 && break; sleep 1; done; echo ready sway=$(pgrep -xc sway)' | sed 's/^/  /'

for f in ime-setup.sh ime-launch.sh ime-test.html; do $SCP "$QCI/$f" "root@127.0.0.1:/tmp/$f" >/dev/null 2>&1; done
$SCP "$QCI/cdp-eval.mjs" "root@127.0.0.1:/tmp/cdp-eval.mjs" >/dev/null 2>&1
cat > "$OUT/focus.js" <<'JS'
(() => { const el = document.getElementById('ai-input'); if (!el) return 'NO_INPUT';
  el.click(); el.focus(); el.value = '';
  return JSON.stringify({focused: document.activeElement === el, tag: document.activeElement && document.activeElement.id}); })()
JS
$SCP "$OUT/focus.js" "root@127.0.0.1:/tmp/focus.js" >/dev/null 2>&1
ssh_run 'chmod 755 /tmp/ime-setup.sh /tmp/ime-launch.sh; cp /tmp/ime-test.html /tmp/ime.html; ls -l /tmp/focus.js /tmp/cdp-eval.mjs | head -2' | sed 's/^/  /'

ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/ime-setup.sh"' >"$OUT/01-fcitx.txt" 2>&1
echo "  fcitx im=$(sed -n 's/^im=//p' "$OUT/01-fcitx.txt" | head -1) state=$(sed -n 's/^state=//p' "$OUT/01-fcitx.txt" | head -1)"
ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/ime-launch.sh 9337"' | sed 's/^/  /'
sleep 2
echo "  聚焦输入框："
ssh_run 'su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; /opt/node/bin/node /tmp/cdp-eval.mjs 9337 /tmp/focus.js"' | sed 's/^/    /'
sleep 2
python3 "$QCI/qmp-keys.py" "$QMP" "nihao" >/dev/null 2>&1
sleep 3
$SCP "root@127.0.0.1:/tmp/wd.log" "$OUT/wd.log" >/dev/null 2>&1
log "wd.log $(stat -c%s "$OUT/wd.log" 2>/dev/null || echo 0) 字节"
echo "=== 关键 grep（聚焦后）==="
for pat in 'zwp_text_input_manager_v3' 'get_text_input' 'enable' 'set_preedit_string' 'show_input_panel' 'commit_string'; do
  printf '%-28s %s\n' "$pat" "$(grep -c "$pat" "$OUT/wd.log" 2>/dev/null | tr -dc '0-9')"
done
echo
echo "=== text_input 原文 ==="
grep -nE 'zwp_text_input|get_text_input|set_preedit|commit_string|enable' "$OUT/wd.log" 2>/dev/null | head -20
