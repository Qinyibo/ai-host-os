#!/usr/bin/env bash
# virgl-shot2.sh —— 正确取 sway output 名再 grim
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/virgl"
KEY="$WORK/hot/id_ed25519"
PORT="${VIRGL_SSH_PORT:-2225}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"

cat > "$STATE/shot2.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }
SK=$(ls /run/ai-shell/sway-ipc.*.sock 2>/dev/null | head -1)
echo "swaysock=$SK"
echo "== sway 日志里的渲染器 =="
grep -i -e "EGL" -e "renderer" -e "GLES" -e "pixman" -e "backend" /tmp/sway-gl.log 2>/dev/null | head -10
echo "== outputs =="
AS "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 SWAYSOCK=$SK; swaymsg -t get_outputs" 2>&1 | head -20
NAME=$(AS "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 SWAYSOCK=$SK; swaymsg -t get_outputs 2>/dev/null | grep -o '\"name\": \"[^\"]*\"' | head -1 | cut -d'\"' -f4")
echo "output_name=${NAME:-EMPTY}"
AS "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 HOME=/var/lib/ai-shell SWAYSOCK=$SK; grim -o \"${NAME:-HEADLESS-1}\" /tmp/gl-shot.png; ls -l /tmp/gl-shot.png" 2>&1 | tail -3
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/shot2.sh" root@127.0.0.1:/tmp/shot2.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] || { log "scp 失败"; exit 1; }
$SSH 'bash /tmp/shot2.sh' 2>&1 | sed 's/^/  /'
$SCP root@127.0.0.1:/tmp/gl-shot.png "$STATE/01-gl-desktop.png" 2>/dev/null && \
  python3 "$QCI/pixel-stats.py" "$STATE/01-gl-desktop.png" | sed 's/^/  /' || log "仍无截图"
