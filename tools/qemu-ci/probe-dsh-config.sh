#!/usr/bin/env bash
# 看 dsh headless profile 的组成（离线，不触发模型调用）。
set -uo pipefail
ART=/srv/ai-host-os/artifacts
export PATH="$ART/node/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
export DSH_HOME="$ART/dsh-home"
mkdir -p "$DSH_HOME"
DSH="$ART/dsh/node_modules/.bin/dsh"

echo "== dump-config (headless) 前 80 行 =="
timeout 120 "$DSH" --profile headless --dump-config 2>&1 | head -80
echo
echo "== profiles 目录 =="
ls -la "$DSH_HOME/profiles" 2>/dev/null | head
