#!/bin/bash
# ime-native.sh —— guest 里的原生 Wayland 客户端对照（foot 是 native text-input-v3 客户端）
#   用法: ime-native.sh           起窗口，读一行写进 /tmp/native-ime.txt
#         ime-native.sh read      打印文件内容
#
# 坑（2026-11-26 踩过两次）：从 root 的 ssh 会话里 su 过来时，foot 继承的 cwd 是 /root，
# 它会报 `failed to change working directory to /root: Permission denied` 然后直接退出，
# 于是 pgrep 永远是 0。所以这里**先 cd 到可写目录再起**。
set -u
if [ "${1:-}" = "read" ]; then cat /tmp/native-ime.txt 2>/dev/null; exit 0; fi
export HOME=/var/lib/ai-shell
export XDG_RUNTIME_DIR=/run/ai-shell
export WAYLAND_DISPLAY=wayland-1
export SWAYSOCK="$(ls /run/ai-shell/sway-ipc.*.sock 2>/dev/null | head -1)"

cd /tmp || exit 1
pkill -x foot 2>/dev/null || true
sleep 1
rm -f /tmp/native-ime.txt
setsid foot --app-id=foot-ime -D /tmp sh -c 'IFS= read -r line; printf "%s" "$line" > /tmp/native-ime.txt; sleep 60' \
  >/tmp/foot.log 2>&1 </dev/null &
for i in $(seq 1 20); do pgrep -x foot >/dev/null 2>&1 && break; sleep 0.5; done
sleep 4
echo "foot_procs=$(pgrep -xc foot)"
[ -s /tmp/foot.log ] && { echo "--- foot.log ---"; head -5 /tmp/foot.log; }
echo "--- sway 树里的 foot con ---"
swaymsg -t get_tree 2>/dev/null | grep -E '"app_id": "foot' | head -2
swaymsg '[app_id=foot-ime] focus' 2>&1 | head -2
