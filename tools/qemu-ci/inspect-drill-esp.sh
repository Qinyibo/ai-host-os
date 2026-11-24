#!/usr/bin/env bash
# 检查演练镜像的 ESP：grub.cfg 与 grubenv 内容
set -uo pipefail
IMG=/srv/ai-host-os/images/ai-host-os-drill.img
RAW=/srv/ai-host-os/build/drill-esp.raw
MP=/srv/ai-host-os/build/drill-esp
[ -f "$IMG" ] || { echo "no $IMG"; exit 1; }
qemu-img convert -O raw "$IMG" "$RAW"
L=$(losetup -f --show -P "$RAW"); sleep 1
mkdir -p "$MP"
if mount -o ro "${L}p1" "$MP"; then
  echo "== grub.cfg =="; cat "$MP/boot/grub/grub.cfg"
  echo "== grubenv (od) =="; od -c "$MP/boot/grub/grubenv" | head -4
  echo "== grubenv (editenv) =="; grub-editenv "$MP/boot/grub/grubenv" list 2>&1
  umount "$MP"
else
  echo "ESP mount failed"
fi
losetup -d "$L"
rm -f "$RAW"
