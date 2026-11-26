#!/usr/bin/env bash
set -uo pipefail
KEY=/srv/ai-host-os/hot/id_ed25519
SSH="ssh -i $KEY -p 2224 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o LogLevel=ERROR root@127.0.0.1"
$SSH 'set -u
PORT=$(cat /run/ai-host/ui.port); TOK=$(cat /run/ai-host/ui.token)
echo "== /api/search?q=term =="
curl -s -H "X-Ai-Token: $TOK" "http://127.0.0.1:$PORT/api/search?q=term" | head -c 500; echo
echo "== POST /api/launch terminal.desktop =="
curl -s -X POST -H "X-Ai-Token: $TOK" -H "Content-Type: application/json" \
  -d "{\"id\":\"terminal.desktop\"}" "http://127.0.0.1:$PORT/api/launch"; echo
sleep 5
echo "== sway tree =="
SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock | head -1)
su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 SWAYSOCK=$SWAYSOCK; swaymsg -t get_tree" | grep -e app_id -e "\"name\"" | head -14
echo "== foot 进程 =="
pgrep -af "foot" | head -3
echo "== app 日志 =="
tail -5 /tmp/app-terminal.desktop.log 2>/dev/null' 2>&1
