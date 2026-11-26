#!/usr/bin/env bash
# 临时现场查看（本轮自建，用完删）
set -u
echo "== demo 脚本进程 =="
pgrep -af 'demo-flow|finaldemo|shoot6|quickdemo' | grep -v pgrep || echo none
echo "== qemu =="
pgrep -af 'qemu-system-x86_64' | grep -v pgrep | wc -l
echo "== 端口 2224 =="
ss -ltnp 2>/dev/null | grep ':2224' || echo free
echo "== 日志 =="
ls -lt /tmp/demo-run1?.log /tmp/demo-final.out 2>/dev/null | head -5
echo "== demo-final 尾 =="
tail -5 /tmp/demo-final.out 2>/dev/null
echo "== 证据 =="
ls -l /mnt/d/AI-Host-OS/docs/evidence/demo-flow/ 2>/dev/null | tail -8
