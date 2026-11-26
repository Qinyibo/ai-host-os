#!/usr/bin/env bash
# usability-vm.sh —— 起一台「用户视角」的 VM：镜像原样（**不做热注入**），VM 起来后不关，
# 由后续步骤用 QMP 真鼠标键盘操作、grim 截图。
#
# 说明：ssh 只用于「观察」（截图/查窗口树/读状态），**不用它触发任何界面动作**；
# 所有操作都是 QMP 的鼠标与键盘事件（等价于用户手动点）。
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STAMP="$(date +%Y%m%d-%H%M%S)"
STATE="$WORK/run/usability"; OUT="$REPO/out/usability-$STAMP"
IMG="${DEMO_IMG:-$IMAGES/ai-host-os-demo.img}"
KEY="$WORK/hot/id_ed25519"
PORT="${USABILITY_SSH_PORT:-2244}"
QMP="$STATE/qmp.sock"
mkdir -p "$STATE" "$OUT"
echo "$OUT" > "$STATE/outdir"
rm -f "$STATE/disk.qcow2" "$QMP"
cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
setsid nohup qemu-system-x86_64 -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
  -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 -vga none -device virtio-gpu-pci \
  -device virtio-rng-pci -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22" \
  -device virtio-net-pci,netdev=n0 -chardev "file,id=ser0,path=$STATE/serial.log" \
  -serial chardev:ser0 -qmp "unix:$QMP,server=on,wait=off" -display none -no-reboot 9>&- >"$STATE/qemu.out" 2>&1 &
echo $! > "$STATE/qemu.pid"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
for _ in $(seq 1 180); do $SSH true 2>/dev/null && break; sleep 1; done
$SSH true 2>/dev/null || { echo "VM 未就绪"; exit 1; }
echo "ssh_ready"
# 等桌面会话起来（sway + kiosk）。只观察，不动界面。
for i in $(seq 1 120); do
  n=$($SSH 'pgrep -xc sway; pgrep -fc "remote-debugging-port=9333"' 2>/dev/null | tr '\n' ' ')
  echo "  [$i] sway/chrome=$n"
  set -- $n
  [ "${1:-0}" -ge 1 ] && [ "${2:-0}" -ge 1 ] && break
  sleep 2
done
sleep 5
echo "qmp=$QMP"
echo "ssh_port=$PORT"
echo "out=$OUT"
$SSH 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1; ls -l /tmp/shot.png' 2>&1 | tail -2
