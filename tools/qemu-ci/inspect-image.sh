#!/usr/bin/env bash
# 只读检查磁盘镜像内容（不修改镜像）。
set -euo pipefail
source "$(dirname "$0")/lib.sh"

[ -f "$DISK_IMG" ] || die "镜像不存在: $DISK_IMG"
LOOP="$(losetup -f --show -P -r "$DISK_IMG")"
MP="$WORK/build/inspect-root"
mkdir -p "$MP"
cleanup() { set +e; umount "$MP" 2>/dev/null; losetup -d "$LOOP" 2>/dev/null; }
trap cleanup EXIT

for _ in $(seq 1 20); do [ -b "${LOOP}p2" ] && break; sleep 0.2; done
mount -o ro "${LOOP}p2" "$MP"

echo "== units =="
ls -l "$MP/etc/systemd/system/" 2>&1 | head -20
echo "== wants =="
ls -l "$MP/etc/systemd/system/multi-user.target.wants/" 2>&1 | head -20
echo "== collect.sh =="
ls -l "$MP/usr/local/lib/ai-ci/" 2>&1
echo "== zram config =="
cat "$MP/etc/systemd/zram-generator.conf" 2>&1
echo "== sysctl =="
cat "$MP/etc/sysctl.d/99-ai-host.conf" 2>&1 | head -5
echo "== logind =="
cat "$MP/etc/systemd/logind.conf.d/ai-host.conf" 2>&1
echo "== slices =="
ls -l "$MP/etc/systemd/system/"*.slice 2>&1
echo "== fstab =="
cat "$MP/etc/fstab" 2>&1
echo "== boot files =="
ls -l "$MP/boot/" 2>&1 | head -10
echo "== getty mask =="
ls -l "$MP/etc/systemd/system/getty@tty1.service" 2>&1
echo "== chroot apt log tail =="
cat "$MP/tmp/chroot-apt.log" 2>&1 | tail -5
