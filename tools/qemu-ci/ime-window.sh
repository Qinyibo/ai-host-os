#!/bin/bash
# ime-window.sh —— 在 guest 里以 ai-shell 身份起一个 IME 测试窗口
#   用法: ime-window.sh <cdp_port> [--ime]
#   --ime  = 带 --enable-wayland-ime（Chromium 的 Wayland text-input-v3 开关）
# 关键点：窗口必须在 fcitx5 已经起来之后启动，Chromium 才会在创建时看到 input-method 协议。
set -u
PORT="${1:?用法: ime-window.sh <cdp_port> [--ime]}"
FLAG="${2:-}"
export HOME=/var/lib/ai-shell
export XDG_RUNTIME_DIR=/run/ai-shell
export WAYLAND_DISPLAY=wayland-1
export LD_LIBRARY_PATH="/usr/local/lib/ai-host/kiosk-libs${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export GOOGLE_API_KEY=no GOOGLE_DEFAULT_CLIENT_ID=no GOOGLE_DEFAULT_CLIENT_SECRET=no

EXTRA=""
[ "$FLAG" = "--ime" ] && EXTRA="--enable-wayland-ime"

pkill -f "remote-debugging-port=$PORT" 2>/dev/null || true
sleep 1
setsid /opt/chromium-full/chrome-linux/chrome \
  --ozone-platform=wayland --disable-gpu $EXTRA \
  --app=file:///tmp/ime.html \
  --user-data-dir="/var/lib/ai-shell/prof-ime-$PORT" \
  --remote-debugging-port="$PORT" \
  --no-first-run --no-default-browser-check --disable-session-crashed-bubble \
  --hide-scrollbars --disable-infobars >/tmp/chrome-ime-$PORT.log 2>&1 < /dev/null &

for i in $(seq 1 30); do
  curl -sf -m 2 "http://127.0.0.1:$PORT/json/version" >/dev/null 2>&1 && { echo "cdp_ready port=$PORT"; break; }
  sleep 1
done
sleep 2
PID=$(pgrep -f "remote-debugging-port=$PORT" | head -1)
echo "chrome_pid=$PID"
# 让这个窗口拿焦点，QMP 的按键才会进到页面。按 pid 认窗口：
# 用 app_id 会把 kiosk 的面板窗口也一起匹配进来（两个 chrome 窗口同 app_id）。
if [ -n "${PID:-}" ]; then
  swaymsg "[pid=$PID] focus" 2>&1 | head -3
  swaymsg -t get_tree 2>/dev/null | grep -A2 "\"pid\": $PID" | grep -E '"name"|"app_id"' | head -4
fi
