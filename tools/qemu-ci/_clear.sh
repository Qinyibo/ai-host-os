#!/usr/bin/env bash
# 清场：杀掉所有 demo 脚本与 qemu，清锁与 run 目录（本轮自建，用完删）
set -u
pkill -9 -f 'tools/qemu-ci/demo-flow.sh' 2>/dev/null
pkill -9 -f 'tools/qemu-ci/finaldemo.sh' 2>/dev/null
pkill -9 -f 'tools/qemu-ci/shoot6.sh' 2>/dev/null
pkill -9 -f 'qemu-system-x86_64' 2>/dev/null
sleep 3
rm -rf /tmp/ai-demo-flow.lock.d /tmp/ai-demo-flow.lock
STATE=/srv/ai-host-os/run/demo-flow
rm -f "$STATE/disk.qcow2" "$STATE/data.img" "$STATE/qmp.sock" "$STATE/serial.log" "$STATE/qemu.pid" "$STATE/step3.sh"
# 已提交的证据 docs/evidence/ 绝不在这里删（清场只清本轮 run/out 产物）
rm -rf /mnt/d/AI-Host-OS/out/demo-* 2>/dev/null
echo "qemu=$(pgrep -c qemu-system-x86_64 || echo 0)"
ss -ltn 2>/dev/null | grep ':2224' || echo port-free
echo cleared
