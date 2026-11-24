#!/usr/bin/env bash
# 探测 dsh headless 的运行前提：是否需要模型凭证、有没有离线/自检模式。
set -uo pipefail
ART=/srv/ai-host-os/artifacts
export PATH="$ART/node/bin:$PATH"
export DSH_HOME="$ART/dsh-home"
mkdir -p "$DSH_HOME"
DSH="$ART/dsh/node_modules/.bin/dsh"

echo "== dsh headless --help =="
timeout 60 "$DSH" headless --help 2>&1 | head -50
echo
echo "== 环境里有没有模型相关变量 =="
env | grep -iE 'deepseek|openai|api_key|base_url' | sed 's/=.*/=<set>/' || echo "(none)"
echo
echo "== dsh --dump-config 前 40 行 =="
timeout 90 "$DSH" --dump-config 2>&1 | head -40
echo
echo "== dsh 目录体积 top =="
du -sh "$ART/dsh/node_modules"/* 2>/dev/null | sort -rh | head -8
