#!/bin/bash
# kiosk-ime-debug.sh —— 在 guest 里以 ai-shell 身份：停掉 kiosk 服务，用 WAYLAND_DEBUG=1 手动起
# kiosk 的真实窗口（ai-shell-window.sh，已带 --enable-wayland-ime），日志落 /tmp/wd-kiosk.log
set -u
export HOME=/var/lib/ai-shell
export XDG_RUNTIME_DIR=/run/ai-shell
export WAYLAND_DISPLAY=wayland-1
export LD_LIBRARY_PATH="/usr/local/lib/ai-host/kiosk-libs${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export GOOGLE_API_KEY=no GOOGLE_DEFAULT_CLIENT_ID=no GOOGLE_DEFAULT_CLIENT_SECRET=no

systemctl stop ai-shell-kiosk 2>/dev/null || true
pkill -f 'chrome-linux/chrome' 2>/dev/null || true
sleep 2
: > /tmp/wd-kiosk.log
WAYLAND_DEBUG=1 setsid /usr/local/lib/ai-host/ai-shell-window.sh >/tmp/wd-kiosk.log 2>&1 </dev/null &
for i in $(seq 1 40); do
  curl -sf -m 2 "http://127.0.0.1:9333/json/version" >/dev/null 2>&1 && { echo "cdp_ready"; break; }
  sleep 1
done
sleep 3
PID=$(pgrep -f 'chrome-linux/chrome .*--app=' | head -1)
echo "chrome_pid=${PID:-none} wd_bytes=$(stat -c%s /tmp/wd-kiosk.log 2>/dev/null || echo 0)"
echo "--- 真实启动参数（应当含 --enable-wayland-ime）---"
tr '\0' ' ' < "/proc/${PID:-1}/cmdline" 2>/dev/null | head -c 600; echo
SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock 2>/dev/null | head -1)
export SWAYSOCK
[ -n "${PID:-}" ] && swaymsg "[pid=$PID] focus" 2>&1 | head -2
