#!/bin/bash
# ime-launch.sh —— 在 guest 里以 ai-shell 身份起一个 WAYLAND_DEBUG=1 的 Chromium 测试窗口
#   用法: ime-launch.sh <cdp_port>
set -u
PORT="${1:?用法: ime-launch.sh <cdp_port>}"
export HOME=/var/lib/ai-shell
export XDG_RUNTIME_DIR=/run/ai-shell
export WAYLAND_DISPLAY=wayland-1
export LD_LIBRARY_PATH="/usr/local/lib/ai-host/kiosk-libs${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export GOOGLE_API_KEY=no GOOGLE_DEFAULT_CLIENT_ID=no GOOGLE_DEFAULT_CLIENT_SECRET=no

pkill -f "remote-debugging-port=$PORT" 2>/dev/null || true
sleep 1
: > /tmp/wd.log
WAYLAND_DEBUG=1 setsid /opt/chromium-full/chrome-linux/chrome \
  --ozone-platform=wayland --disable-gpu --enable-wayland-ime \
  --enable-features=WaylandTextInputV3 \
  --app=file:///tmp/ime.html \
  --user-data-dir="/var/lib/ai-shell/prof-wl-$PORT" \
  --remote-debugging-port="$PORT" \
  --no-first-run --no-default-browser-check --disable-session-crashed-bubble \
  --hide-scrollbars --disable-infobars >/tmp/wd.log 2>&1 < /dev/null &
for i in $(seq 1 30); do
  curl -sf -m 2 "http://127.0.0.1:$PORT/json/version" >/dev/null 2>&1 && { echo "cdp_ready port=$PORT"; break; }
  sleep 1
done
sleep 3
PID=$(pgrep -f "remote-debugging-port=$PORT" | head -1)
echo "chrome_pid=$PID wd_log_bytes=$(stat -c%s /tmp/wd.log 2>/dev/null || echo 0)"
SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock 2>/dev/null | head -1)
export SWAYSOCK
[ -n "${PID:-}" ] && swaymsg "[pid=$PID] focus" 2>&1 | head -2
