#!/bin/bash
# focus-panel.sh —— 截图前把焦点显式给面板窗口（系统 UI），再让调用方等 300ms。
#
# 为什么需要：03/04/06 幕的焦点在业务窗口上，面板按「非激活」渲染会变淡
# （2026-11-26 的交付截图就是这样发白的）。面板是系统 UI，任何时候都该是实色。
set -u
export XDG_RUNTIME_DIR=/run/ai-shell
export WAYLAND_DISPLAY=wayland-1
SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock 2>/dev/null | head -1)
export SWAYSOCK
if [ -z "${SWAYSOCK:-}" ]; then
  echo "no_swaysock"
  exit 1
fi
swaymsg '[app_id="chrome-.*"] focus' 2>&1 | head -2
