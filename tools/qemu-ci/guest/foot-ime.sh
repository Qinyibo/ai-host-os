#!/bin/bash
# 在 guest 里：起 foot（原生 Wayland 客户端）并用真按键打 nihao，用于判定候选面板到底谁不画
set -u
export HOME=/var/lib/ai-shell
export XDG_CONFIG_HOME=/var/lib/ai-shell/.config
export XDG_RUNTIME_DIR=/run/ai-shell
export WAYLAND_DISPLAY=wayland-1
export GTK_IM_MODULE=fcitx QT_IM_MODULE=fcitx XMODIFIERS=@im=fcitx
export DBUS_SESSION_BUS_ADDRESS="$(cat /tmp/fcitx.bus 2>/dev/null)"
SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock 2>/dev/null | head -1); export SWAYSOCK
cd /tmp || exit 1
pkill -f 'foot -D /tmp' 2>/dev/null || true
setsid foot -D /tmp >/tmp/foot.log 2>&1 < /dev/null &
sleep 3
echo "foot_procs=$(pgrep -xc foot)"
swaymsg '[app_id="foot"] focus' >/dev/null 2>&1 || swaymsg '[class="foot"] focus' >/dev/null 2>&1 || true
sleep 1
swaymsg -t get_tree 2>/dev/null | grep -o '"app_id": "[^"]*"' | sort -u | head -5
echo "im_before=$(fcitx5-remote -n 2>&1)"
