#!/bin/bash
# ime-im-debug.sh —— Q3b 取证：给 fcitx5 开 WAYLAND_DEBUG=1，抓它对 zwp_input_method_v2 的交互
#
# 和 ime-system.sh 的唯一区别：fcitx5 进程带 WAYLAND_DEBUG=1，libwayland 的协议日志
# （stderr）与 fcitx5 自身日志一起落 /tmp/fcitx5.log。判据只在本文件外 grep，不改行为。
set -u
export HOME=/var/lib/ai-shell
export XDG_CONFIG_HOME=/var/lib/ai-shell/.config
export XDG_RUNTIME_DIR=/run/ai-shell
export WAYLAND_DISPLAY=wayland-1
export XDG_SESSION_TYPE=wayland
export GTK_IM_MODULE=fcitx QT_IM_MODULE=fcitx XMODIFIERS=@im=fcitx

pkill -f 'fcitx5' 2>/dev/null || true
sleep 1

mkdir -p "$XDG_CONFIG_HOME/fcitx5"
cat > "$XDG_CONFIG_HOME/fcitx5/profile" <<'EOF'
[Groups/0]
Name=Default
Default Layout=us
DefaultIM=pinyin
[Groups/0/Items/0]
Name=keyboard-us
[Groups/0/Items/1]
Name=pinyin
[GroupOrder]
0=Default
EOF
chmod 600 "$XDG_CONFIG_HOME/fcitx5/profile"

rm -f /tmp/fcitx.bus /tmp/fcitx5.log /tmp/fcitx-wd-marker

# 候选面板：$1=0 时关掉 zwp_input_popup_surface_v2，让 classicui 自己开窗口。
# 背景：sway/wlroots 下 fcitx5 会创建 input popup surface（日志里有 get_input_popup_surface），
# 但候选列表一直没上屏；关掉它让 fcitx5 用 classicui 自己的窗口画候选。
POPUP="${1:-1}"
if [ "$POPUP" = "0" ]; then
  mkdir -p "$XDG_CONFIG_HOME/fcitx5/conf"
  printf '[WaylandIM]\nEnableInputPopupSurface=False\n' > "$XDG_CONFIG_HOME/fcitx5/conf/waylandim.conf"
else
  rm -f "$XDG_CONFIG_HOME/fcitx5/conf/waylandim.conf"
fi
setsid dbus-run-session -- bash -c \
  'echo "$DBUS_SESSION_BUS_ADDRESS" > /tmp/fcitx.bus; WAYLAND_DEBUG=1 fcitx5 -d -r >> /tmp/fcitx5.log 2>&1; exec sleep 3600' \
  >/tmp/fcitx-bus.log 2>&1 </dev/null &
for i in $(seq 1 40); do [ -s /tmp/fcitx.bus ] && break; sleep 0.5; done
sleep 5
BUS=$(cat /tmp/fcitx.bus 2>/dev/null)
export DBUS_SESSION_BUS_ADDRESS="$BUS"

# 打一个时间标记：之后的协议行才是「窗口起来以后」的交互
date +%s.%N > /tmp/fcitx-wd-marker

echo "home=$HOME"
echo "bus=$BUS"
echo "procs=$(pgrep -c fcitx5)"
echo "im=$(fcitx5-remote -n 2>&1)"
echo "state=$(fcitx5-remote 2>&1)"
echo "log_bytes=$(stat -c%s /tmp/fcitx5.log 2>/dev/null || echo 0)"
echo "popup_surface_off=$([ "$POPUP" = "0" ] && echo yes || echo no)"
echo "waylandim_conf=$(cat "$XDG_CONFIG_HOME/fcitx5/conf/waylandim.conf" 2>/dev/null | tr '\n' ' ')"
echo "--- bind 阶段（get_input_method）---"
grep -n 'zwp_input_method_manager_v2' /tmp/fcitx5.log 2>/dev/null | head -4
echo "--- pinyin 词库 / 包 ---"
ls -l /usr/share/fcitx5/pinyin/dictionaries/ 2>&1 | head -5
dpkg -l fcitx5-chinese-addons 2>/dev/null | tail -1
