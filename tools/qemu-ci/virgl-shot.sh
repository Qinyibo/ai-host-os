#!/usr/bin/env bash
# virgl-shot.sh —— GL 路径下落幕截图（grim），并取 sway 用的渲染器
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/virgl"
KEY="$WORK/hot/id_ed25519"
PORT="${VIRGL_SSH_PORT:-2225}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"

cat > "$STATE/shot.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }
echo "==0) 装 grim =="
command -v grim >/dev/null 2>&1 && echo "grim 已有" || timeout 60 env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends grim 2>&1 | tail -2
echo "==1) sway 的渲染器（GL 还是 pixman）=="
grep -i -e "Using EGL" -e "renderer" -e "GLES2" -e "pixman" /tmp/sway-gl.log 2>/dev/null | head -8
echo "==2) 起 shell 窗口 =="
PORT_UI=$(cat /run/ai-host/ui.port 2>/dev/null); echo "ui_port=$PORT_UI"
AS "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 GOOGLE_API_KEY=no GOOGLE_DEFAULT_CLIENT_ID=no GOOGLE_DEFAULT_CLIENT_SECRET=no LD_LIBRARY_PATH=/usr/local/lib/ai-host/kiosk-libs; setsid /opt/chromium-full/chrome-linux/chrome --ozone-platform=wayland --app=http://127.0.0.1:$PORT_UI/ --user-data-dir=/var/lib/ai-shell/prof-gl --no-first-run --disable-session-crashed-bubble --hide-scrollbars > /tmp/chrome-gl.log 2>&1 &"
sleep 12
echo "chrome=$(pgrep -fc chromium-full)"
AS "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock | head -1); swaymsg -t get_tree | grep -c app_id"
echo "==3) grim 截图 =="
OUT=$(AS "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 HOME=/var/lib/ai-shell; swaymsg -t get_outputs 2>/dev/null | sed -n 's/.*\"name\": \"\\([^\"]*\\)\".*/\\1/p' | head -1")
echo "output=${OUT:-none}"
AS "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 HOME=/var/lib/ai-shell; grim -o \"${OUT:-wayland-1}\" /tmp/gl-shot.png 2>&1; ls -l /tmp/gl-shot.png"
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/shot.sh" root@127.0.0.1:/tmp/shot.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] || { log "scp 失败"; exit 1; }
$SSH 'bash /tmp/shot.sh' 2>&1 | sed 's/^/  /'
$SCP root@127.0.0.1:/tmp/gl-shot.png "$STATE/01-gl-desktop.png" 2>/dev/null && \
  python3 "$QCI/pixel-stats.py" "$STATE/01-gl-desktop.png" | sed 's/^/  /' || log "没有拿到 gl-shot.png"
