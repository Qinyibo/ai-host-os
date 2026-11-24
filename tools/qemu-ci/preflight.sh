#!/usr/bin/env bash
# 预检：本机是否支持 loop 分区挂载 + vfat/ext4 + KVM。
# 只在我们自己的工作目录里创建临时镜像，结束后删除自己创建的文件。
set -uo pipefail
W=/srv/ai-host-os/build/preflight
mkdir -p "$W"
IMG="$W/pf.img"
rm -f "$IMG"
truncate -s 128M "$IMG"

echo "kvm_device=$(test -e /dev/kvm && echo yes || echo no)"
echo "loop_free=$(losetup -f 2>&1)"

sgdisk --zap-all "$IMG" >/dev/null 2>&1
sgdisk -n "1:1M:+32M" -t 1:ef00 -n "2:0:0" -t 2:8300 "$IMG" >/dev/null 2>&1

LOOP=$(losetup -f --show -P "$IMG" 2>&1)
echo "loop=$LOOP"
for _ in $(seq 1 20); do [ -b "${LOOP}p1" ] && [ -b "${LOOP}p2" ] && break; sleep 0.2; done

rc=0
if [ -b "${LOOP}p1" ]; then
  echo "part_scan=ok"
  mkfs.vfat -F32 "${LOOP}p1" >/dev/null 2>&1 && echo "mkfs.vfat=ok" || { echo "mkfs.vfat=FAIL"; rc=1; }
  mkfs.ext4 -q -F "${LOOP}p2" >/dev/null 2>&1 && echo "mkfs.ext4=ok" || { echo "mkfs.ext4=FAIL"; rc=1; }
  mkdir -p "$W/m"
  if mount "${LOOP}p2" "$W/m" 2>/dev/null; then
    echo "mount_ext4=ok"
    touch "$W/m/probe" && echo "write_ext4=ok"
    umount "$W/m"
  else
    echo "mount_ext4=FAIL"; rc=1
  fi
  if mount "${LOOP}p1" "$W/m" 2>/dev/null; then
    echo "mount_vfat=ok"; touch "$W/m/probe" && echo "write_vfat=ok"; umount "$W/m"
  else
    echo "mount_vfat=FAIL"; rc=1
  fi
else
  echo "part_scan=FAIL"; rc=1
fi

losetup -d "$LOOP" 2>/dev/null
rm -f "$IMG"
[ -d "$W/m/probe" ] && rmdir "$W/m/probe" 2>/dev/null
echo "preflight_rc=$rc"
exit $rc
