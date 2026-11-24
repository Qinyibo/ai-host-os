#!/usr/bin/env bash
# 用 guest 里的 awk 实现（mawk）验证 PSS 解析，定位 "pss_mb=0" 的原因。
set -uo pipefail
command -v mawk >/dev/null 2>&1 || { apt-get install -y --no-install-recommends mawk >/dev/null 2>&1; }
echo "mawk: $(mawk -W version 2>&1 | head -1)"
PID=1
echo "--- gawk ---"
awk '/^Pss:/{s+=$2} END{printf "%d\n", s/1024}' "/proc/$PID/smaps_rollup"
echo "--- mawk ---"
mawk '/^Pss:/{s+=$2} END{printf "%d\n", s/1024}' "/proc/$PID/smaps_rollup"
echo "--- mawk 原样 $-值 ---"
mawk '/^Pss:/{print "line:["$0"] field2:["$2"]"}' "/proc/$PID/smaps_rollup"
