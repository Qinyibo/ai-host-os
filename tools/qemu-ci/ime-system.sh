#!/bin/bash
# ime-system.sh —— 在 guest 里以 ai-shell 身份把 fcitx5 起干净（Chief 2026-11-26 指定的环境）
#
# 与上一轮的区别：这次用 dbus-run-session 给 fcitx5 一个**自己的会话总线**，
# 并把总线地址落盘 (/tmp/fcitx.bus)，后面所有 fcitx5-remote 都复用它 —— 否则
# `fcitx5-remote -n` 永远报 `Failed to create dbus connection`（第一刀就是这个坑）。
# 注意：用 `bash -c '... fcitx5 -d -r; exec sleep 3600'` 让总线活着，
# 因为 `dbus-run-session -- fcitx5 -d` 会在 fcitx5 守护化后立刻把总线拆掉。
set -u
export HOME=/var/lib/ai-shell
export XDG_CONFIG_HOME=/var/lib/ai-shell/.config
export XDG_RUNTIME_DIR=/run/ai-shell
export WAYLAND_DISPLAY=wayland-1
export XDG_SESSION_TYPE=wayland
export GTK_IM_MODULE=fcitx QT_IM_MODULE=fcitx XMODIFIERS=@im=fcitx

pkill -f 'fcitx5' 2>/dev/null || true
sleep 1

# profile 必须写在 fcitx5 真正会读的 HOME 下（上一轮踩过 /home/ai-shell 与 /var/lib/ai-shell 不一致）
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

rm -f /tmp/fcitx.bus /tmp/fcitx5.log
setsid dbus-run-session -- bash -c \
  'echo "$DBUS_SESSION_BUS_ADDRESS" > /tmp/fcitx.bus; fcitx5 -d -r > /tmp/fcitx5.log 2>&1; exec sleep 3600' \
  >/tmp/fcitx-bus.log 2>&1 </dev/null &
for i in $(seq 1 40); do [ -s /tmp/fcitx.bus ] && break; sleep 0.5; done
sleep 5
BUS=$(cat /tmp/fcitx.bus 2>/dev/null)
export DBUS_SESSION_BUS_ADDRESS="$BUS"

echo "home=$HOME"
echo "xdg_config=$XDG_CONFIG_HOME"
echo "profile_exists=$( [ -s "$XDG_CONFIG_HOME/fcitx5/profile" ] && echo yes || echo no )"
echo "bus=$BUS"
echo "procs=$(pgrep -c fcitx5)"
echo "im=$(fcitx5-remote -n 2>&1)"
echo "open_rc=$(fcitx5-remote -o >/dev/null 2>&1; echo $?)"
echo "reload_rc=$(fcitx5-remote -c >/dev/null 2>&1; echo $?)"
echo "im_after=$(fcitx5-remote -n 2>&1)"
echo "state=$(fcitx5-remote 2>&1)"
echo "--- fcitx5.log 关键行 ---"
grep -E 'Loaded addon pinyin|Loaded addon waylandim|classicui|DefaultIM|Group 0|pinyin' /tmp/fcitx5.log 2>/dev/null | head -6
