#!/bin/bash
# 校准测试用指针：把加速设成 flat、灵敏度 0（只影响输入设备参数，不动任何界面状态）
export XDG_RUNTIME_DIR=/run/ai-shell
export WAYLAND_DISPLAY=wayland-1
export SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock 2>/dev/null | head -1)
swaymsg input '*' accel_profile flat
swaymsg input '*' pointer_accel 0
swaymsg -t get_inputs 2>/dev/null | grep -E 'identifier|accel' | head -6
