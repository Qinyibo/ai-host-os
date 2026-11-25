#!/usr/bin/env bash
# demo 浏览器链路实拍：起 demo 镜像 → QMP 注入三条命令 → 截屏到 docs/evidence/demo-03-browser.png
set -uo pipefail
source "$(dirname "$0")/lib.sh"

DEMO_IMG="$IMAGES/ai-host-os-demo.img"
STATE="$WORK/run/demo-browser"
OUT="$REPO/docs/evidence"
mkdir -p "$STATE" "$OUT"
[ -f "$DEMO_IMG" ] || die "没有 demo 镜像"

cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
rm -f "$STATE/disk.qcow2" "$STATE/qmp.sock"
qemu-img create -q -f qcow2 -F raw -b "$DEMO_IMG" "$STATE/disk.qcow2"

qemu-system-x86_64 \
  -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
  -drive "file=$STATE/disk.qcow2,if=virtio,format=qcow2" \
  -device virtio-vga -device virtio-rng-pci \
  -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
  -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
  -qmp "unix:$STATE/qmp.sock,server=on,wait=off" \
  -display none -no-reboot >"$STATE/qemu.out" 2>&1 &
QPID=$!
trap 'kill $QPID 2>/dev/null' EXIT

for _ in $(seq 1 180); do
  [ -S "$STATE/qmp.sock" ] && grep -aq 'root@ai-host-ci' "$STATE/serial.log" 2>/dev/null && break
  sleep 1
done
sleep 3

keys() { python3 "$QCI/qmp-keys.py" "$STATE/qmp.sock" "$1" --enter >/dev/null 2>&1; }
shot() {
  python3 "$QCI/qmp-screendump.py" "$STATE/qmp.sock" "$STATE/shot.ppm" 20 >/dev/null 2>&1
  python3 "$QCI/ppm2png.py" "$STATE/shot.ppm" "$1" >/dev/null
}

keys "cat /ai/browser/pool"
sleep 3
keys "echo '{\"owner_task_id\":\"t01\",\"url\":\"https://excalidraw.com\"}' > /ai/browser/new_space; sleep 3; ls /ai/browser/spaces/"
sleep 10
keys "sid=\$(ls /ai/browser/spaces/ | head -1); echo '{\"op\":\"snapshot\"}' > \"/ai/browser/spaces/\$sid/ctl\"; sleep 3"
sleep 8
keys "cat \"/ai/browser/spaces/\$sid/snapshot\" | head -20"
sleep 5
shot "$OUT/demo-03-browser.png"
echo "SHOT $OUT/demo-03-browser.png"
kill $QPID 2>/dev/null
trap - EXIT
