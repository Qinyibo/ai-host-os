#!/bin/bash
# ai-panel.sh —— 开合桌面面板（Chromium 浮动窗口）。
#   ai-panel.sh toggle|expand|collapse
# 面板几何由 ai-fused 的 POST /api/panel 改（sway IPC），这里只是「按键 → 后端」的桥。
set -u
OP="${1:-toggle}"
PORT_FILE=/run/ai-host/ui.port
TOKEN_FILE=/run/ai-host/ui.token

for _ in $(seq 1 40); do
  [ -s "$PORT_FILE" ] && [ -s "$TOKEN_FILE" ] && break
  sleep 0.25
done
PORT=$(tr -dc '0-9' < "$PORT_FILE" 2>/dev/null)
TOK=$(cat "$TOKEN_FILE" 2>/dev/null)
[ -n "${PORT:-}" ] || { echo "ai-panel: 没有 ui.port" >&2; exit 1; }

# token 只在本进程内存里用，不写日志、不进命令行（避免 ps 泄露：curl 的 -H 会出现在 /proc）
curl -s -m 5 -X POST -H "X-Ai-Token: $TOK" -H 'Content-Type: application/json' \
  -d "{\"op\":\"$OP\"}" "http://127.0.0.1:${PORT}/api/panel" >/dev/null 2>&1
