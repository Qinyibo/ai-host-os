#!/bin/bash
# ime-im-state.sh —— 用 fcitx5 自己的会话总线问一次状态（打字之后调用）
set -u
export HOME=/var/lib/ai-shell
export XDG_CONFIG_HOME=/var/lib/ai-shell/.config
export XDG_RUNTIME_DIR=/run/ai-shell
export WAYLAND_DISPLAY=wayland-1
export DBUS_SESSION_BUS_ADDRESS="$(cat /tmp/fcitx.bus 2>/dev/null)"
echo "im=$(fcitx5-remote -n 2>&1)"
echo "state=$(fcitx5-remote 2>&1)"
echo "log_bytes=$(stat -c%s /tmp/fcitx5.log 2>/dev/null || echo 0)"
