#!/usr/bin/env bash
# 临时：清理残留 demo qemu + 私有快照 demo-flow.sh（用完删除）
set -u
for p in $(pgrep -x qemu-system-x86 2>/dev/null); do
  if tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q 'run/demo-flow/disk.qcow2'; then
    echo "kill leftover qemu pid=$p"
    kill "$p" 2>/dev/null
  fi
done
sleep 2
echo "qemu_left=$(pgrep -cx qemu-system-x86 2>/dev/null || echo 0)"
mkdir -p /srv/ai-host-os/run/solo
cp /mnt/d/AI-Host-OS/tools/qemu-ci/demo-flow.sh /mnt/d/AI-Host-OS/tools/qemu-ci/lib.sh /srv/ai-host-os/run/solo/
md5sum /mnt/d/AI-Host-OS/tools/qemu-ci/demo-flow.sh /srv/ai-host-os/run/solo/demo-flow.sh
ss -ltn 2>/dev/null | grep 2224 || echo port_free
