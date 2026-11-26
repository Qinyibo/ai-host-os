#!/usr/bin/env bash
# 等现场空出来再跑一轮（别的会话每 ~5 分钟起一轮，这里抢空档；本轮自建，用完删）
set -u
for i in $(seq 1 240); do
  if ! pgrep -f 'tools/qemu-ci/demo-flow.sh' >/dev/null 2>&1 && ! pgrep -x qemu-system-x86_64 >/dev/null 2>&1; then
    sleep 3
    if ! pgrep -f 'tools/qemu-ci/demo-flow.sh' >/dev/null 2>&1; then
      echo "slot free at $(date -Is)"
      exec bash /mnt/d/AI-Host-OS/tools/qemu-ci/snapshot-run.sh
    fi
  fi
  sleep 5
done
echo "timeout waiting for free slot"
exit 1
