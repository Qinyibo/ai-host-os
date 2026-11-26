#!/bin/bash
# ai-shot.sh —— 在 guest 内用 grim 抓合成器输出（和 QEMU 用哪块 DRM 卡无关）
# QMP 的 screendump 抓的是 simple-framebuffer（文本控制台），sway 画在 virtio 卡上。
set -u
export XDG_RUNTIME_DIR=/run/ai-shell
export WAYLAND_DISPLAY=wayland-1
export HOME=/var/lib/ai-shell
OUT=$(swaymsg -t get_outputs 2>/dev/null | sed -n 's/.*"name": "\([^"]*\)".*/\1/p' | head -1)
exec grim -o "${OUT:-wayland-1}" /tmp/shot.png
