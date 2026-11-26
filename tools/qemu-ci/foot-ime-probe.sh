#!/usr/bin/env bash
# foot-ime-probe.sh —— 判定候选面板是谁不画：foot（原生 Wayland）里打 nihao 看候选框
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STAMP="$(date +%Y%m%d-%H%M%S)"; STATE="$WORK/run/foot-ime"; OUT="$REPO/out/foot-ime-$STAMP"
IMG="${DEMO_IMG:-$IMAGES/ai-host-os-demo.img}"; KEY="$WORK/hot/id_ed25519"; PORT="${IME_SSH_PORT:-2242}"
QMP="$STATE/qmp.sock"; mkdir -p "$STATE" "$OUT"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
ssh_run() { local c="$1" o; for _ in 1 2 3; do o=$($SSH "$c" 2>&1) && { printf '%s\n' "$o"; return 0; }; sleep 1; done; printf '%s\n' "$o"; return 1; }
cleanup() { local rc=${1:-$?}; trap - EXIT INT TERM; pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null; log "退出清理：VM 已停止"; exit "$rc"; }
trap cleanup EXIT

log "启动 VM（ssh $PORT）"
rm -f "$STATE/disk.qcow2" "$QMP"; cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
setsid nohup qemu-system-x86_64 -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
  -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 -vga none -device virtio-gpu-pci \
  -device virtio-rng-pci -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22" \
  -device virtio-net-pci,netdev=n0 -chardev "file,id=ser0,path=$STATE/serial.log" \
  -serial chardev:ser0 -qmp "unix:$QMP,server=on,wait=off" -display none -no-reboot 9>&- >"$STATE/qemu.out" 2>&1 &
for _ in $(seq 1 180); do $SSH true 2>/dev/null && break; sleep 1; done
$SSH true 2>/dev/null || die "VM 未就绪"
ssh_run 'for i in $(seq 1 90); do pgrep -x sway >/dev/null 2>&1 && break; sleep 1; done; echo sway=$(pgrep -xc sway)' | sed 's/^/  /'

for f in ime-im-debug.sh ime-im-switch.sh ime-im-state.sh foot-ime.sh; do
  $SCP "$QCI/guest/$f" "root@127.0.0.1:/tmp/$f" >/dev/null 2>&1
done

log "① fcitx5（pinyin）"
ssh_run "su -s /bin/bash ai-shell -c 'bash /tmp/ime-im-debug.sh 1'" | tee "$OUT/01-fcitx.txt" | sed 's/^/  /'

log "② foot 起窗口并聚焦"
ssh_run "su -s /bin/bash ai-shell -c 'bash /tmp/foot-ime.sh'" | tee "$OUT/02-foot.txt" | sed 's/^/  /'
sleep 2

log "③ 真按键 nihao"
# foot 里也得先把「当前输入法」切到 pinyin（profile 只保证 addon 加载，见 Q3b）
ssh_run "su -s /bin/bash ai-shell -c 'bash /tmp/ime-im-switch.sh pinyin'" | tee "$OUT/02b-switch.txt" | sed 's/^/  /'
sleep 1
for ch in n i h a o; do
  python3 "$QCI/qmp-keys.py" "$QMP" "$ch" >/dev/null 2>&1
  sleep 0.2
done
sleep 2
ssh_run 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1; ls -l /tmp/shot.png' | sed 's/^/  /'
$SCP "root@127.0.0.1:/tmp/shot.png" "$OUT/03-foot-preedit.png" >/dev/null 2>&1
echo "  截图字节=$(stat -c%s "$OUT/03-foot-preedit.png" 2>/dev/null || echo 0)"

log "④ fcitx5 状态 / 候选 popup 计数"
ssh_run "su -s /bin/bash ai-shell -c 'bash /tmp/ime-im-state.sh'" | tee "$OUT/04-state.txt" | sed 's/^/  /'
$SCP "root@127.0.0.1:/tmp/fcitx5.log" "$OUT/fcitx5-wd.log" >/dev/null 2>&1
for pat in 'get_input_popup_surface' 'wl_surface@.*\.damage' 'commit_string' 'set_preedit_string'; do
  printf '  %-28s %s\n' "$pat" "$(grep -ac -- "$pat" "$OUT/fcitx5-wd.log" 2>/dev/null | tr -dc '0-9')"
done
log "产物：$OUT"
