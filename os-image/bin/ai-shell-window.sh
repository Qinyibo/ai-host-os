#!/bin/bash
# ai-shell-window.sh —— sway 启动后开唯一的 app 窗口（sway 的 exec）
set -u
PORT=$(tr -dc '0-9' < /run/ai-host/ui.port)
[ -n "$PORT" ] || { echo "ai-shell-window: 没有 ui.port" >&2; exit 1; }

export HOME=/var/lib/ai-shell
export XDG_RUNTIME_DIR=/run/ai-shell
export LD_LIBRARY_PATH="/usr/local/lib/ai-host/kiosk-libs${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export GOOGLE_API_KEY=no GOOGLE_DEFAULT_CLIENT_ID=no GOOGLE_DEFAULT_CLIENT_SECRET=no

# 等 sway 的 socket 就绪
for _ in $(seq 1 40); do
  [ -S "$XDG_RUNTIME_DIR/wayland-1" ] || [ -S "$XDG_RUNTIME_DIR/wayland-0" ] && break
  sleep 0.5
done
for d in "$XDG_RUNTIME_DIR"/wayland-*; do [ -S "$d" ] && export WAYLAND_DISPLAY="$(basename "$d")" && break; done

exec /opt/chromium-full/chrome-linux/chrome \
  --ozone-platform=wayland --disable-gpu \
  --enable-wayland-ime --enable-features=WaylandTextInputV3 \
  --app="http://127.0.0.1:${PORT}/?desktop=1&layer=1" \
  --user-data-dir=/var/lib/ai-shell/kiosk \
  --remote-debugging-port=9333 \
  --no-first-run --no-default-browser-check \
  --disable-session-crashed-bubble --hide-scrollbars --disable-infobars \
  --disable-component-update --disable-background-networking \
  --noerrdialogs --disable-features=Translate,MediaRouter
