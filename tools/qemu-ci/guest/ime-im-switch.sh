#!/bin/bash
# ime-im-switch.sh —— 在有活动输入上下文的前提下切换当前输入法，并回读名称
#   用法: ime-im-switch.sh <im_name>   例如 pinyin
set -u
export HOME=/var/lib/ai-shell
export XDG_CONFIG_HOME=/var/lib/ai-shell/.config
export XDG_RUNTIME_DIR=/run/ai-shell
export WAYLAND_DISPLAY=wayland-1
export DBUS_SESSION_BUS_ADDRESS="$(cat /tmp/fcitx.bus 2>/dev/null)"
IM="${1:-pinyin}"
echo "im_before=$(fcitx5-remote -n 2>&1)"
echo "state_before=$(fcitx5-remote 2>&1)"
echo "open_rc=$(fcitx5-remote -o >/dev/null 2>&1; echo $?)"
echo "switch_rc=$(fcitx5-remote -s "$IM" >/dev/null 2>&1; echo $?)"
sleep 1
echo "im_after=$(fcitx5-remote -n 2>&1)"
echo "state_after=$(fcitx5-remote 2>&1)"
echo "--- profile 现在的内容（fcitx5 可能已回写）---"
grep -E 'DefaultIM|Name=' "$XDG_CONFIG_HOME/fcitx5/profile" 2>/dev/null | head -6
