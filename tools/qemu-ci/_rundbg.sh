#!/usr/bin/env bash
# 起一轮带 xtrace 的 demo（本轮自建，用完删）
set -u
TS=$(date +%H%M%S)
LOG=/srv/ai-host-os/run/dbg-$TS.log
cd /mnt/d/AI-Host-OS || exit 1
pkill -9 -f qemu-system-x86_64 2>/dev/null
sleep 2
setsid nohup bash -x tools/qemu-ci/demo-flow.sh >"$LOG" 2>&1 </dev/null &
echo "log=$LOG"
sleep 3
pgrep -af demo-flow | head -2
