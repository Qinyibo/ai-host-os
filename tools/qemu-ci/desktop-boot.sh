#!/usr/bin/env bash
# desktop-boot.sh —— 只把「带 usb-tablet 的桌面 VM」起来（调试用；验收走 desktop-verify.sh）
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/desk"
KEY="$WORK/hot/id_ed25519"
PORT="${DESK_SSH_PORT:-2224}"
IMG="$IMAGES/ai-host-os-demo.img"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o LogLevel=ERROR root@127.0.0.1"
mkdir -p "$STATE"

pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null
sleep 1
rm -f "$STATE/disk.qcow2" "$STATE/qmp.sock" "$STATE/serial.log"
cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
setsid nohup qemu-system-x86_64 \
  -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
  -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 \
  -vga none -device virtio-gpu-pci -device virtio-rng-pci \
  -device qemu-xhci -device usb-tablet,id=tablet0 \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22" -device virtio-net-pci,netdev=n0 \
  -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
  -qmp "unix:$STATE/qmp.sock,server=on,wait=off" -display none -no-reboot 9>&- >"$STATE/qemu.out" 2>&1 &
for _ in $(seq 1 240); do $SSH true 2>/dev/null && { log "VM 就绪"; break; }; sleep 1; done
$SSH true 2>/dev/null || die "VM 未就绪"
$SSH 'systemctl is-active ai-shell-kiosk ai-desktop; pgrep -xc sway'
