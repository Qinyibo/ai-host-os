#!/usr/bin/env bash
# 调试：PSS 采集为什么在 guest 里是 0。
set -uo pipefail
echo "== /proc/1/smaps_rollup 头部 =="
head -3 /proc/1/smaps_rollup
echo
echo "== 单进程 awk =="
awk '/^Pss:/{s+=$2} END{printf "pss=%d kB = %d MB\n", s, s/1024}' /proc/1/smaps_rollup
echo
echo "== 通配 awk =="
awk '/^Pss:/{s+=$2} END{printf "total=%d MB\n", s/1024}' /proc/[0-9]*/smaps_rollup 2>/dev/null
echo "rc=$?"
echo
echo "== 单个文件的权限位 =="
ls -l /proc/1/smaps_rollup
echo
echo "== 用 mawk 版本信息 =="
awk -W version 2>&1 | head -1
