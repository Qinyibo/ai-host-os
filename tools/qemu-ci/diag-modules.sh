#!/usr/bin/env bash
# 诊断：上一个镜像里 /lib/modules 有哪些，zram.ko 在哪。
set -uo pipefail
IMG=/srv/ai-host-os/images/ai-host-os-ci.img
MP=/srv/ai-host-os/build/diag-root
mkdir -p "$MP"
LOOP=$(losetup -f --show -P -r "$IMG")
for _ in $(seq 1 20); do [ -b "${LOOP}p2" ] && break; sleep 0.2; done
mount -o ro "${LOOP}p2" "$MP"
echo "== kernel dirs =="
ls "$MP/lib/modules/" 2>&1
echo "== zram.ko =="
find "$MP/lib/modules" -name 'zram*' 2>/dev/null | head
echo "== module count =="
find "$MP/lib/modules" -name '*.ko*' 2>/dev/null | wc -l
echo "== installed kernel pkgs =="
zgrep -h '^Package: linux-' "$MP/var/lib/dpkg/status" 2>/dev/null | sort -u | head -20
echo "== virtio/vfio =="
find "$MP/lib/modules" -name 'virtio*.ko*' 2>/dev/null | head -5
umount "$MP"
losetup -d "$LOOP"
