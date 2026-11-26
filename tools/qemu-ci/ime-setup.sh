#!/bin/bash
# ime-setup.sh —— 在 guest 里以 ai-shell 身份跑：写死 fcitx5 profile → 起独立 session dbus → 重启 fcitx5
#
# 为什么必须要 dbus：fcitx5-remote 一启动就抛 `Failed to create dbus connection`（第一刀实测），
# 所以先起一个 ai-shell 自己的 session bus，把地址存 /tmp/fcitx-dbus.addr 给后续命令复用。
set -u
export XDG_RUNTIME_DIR=/run/ai-shell
export WAYLAND_DISPLAY=wayland-1
export XDG_SESSION_TYPE=wayland

H="${HOME:-/var/lib/ai-shell}"
mkdir -p "$H/.config/fcitx5"
cat > "$H/.config/fcitx5/profile" <<'EOF'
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
chmod 600 "$H/.config/fcitx5/profile"

echo "HOME=$H"
echo "--- profile ---"
cat "$H/.config/fcitx5/profile"

# session dbus（一个就够，地址落盘）
if [ ! -s /tmp/fcitx-dbus.addr ]; then
  dbus-daemon --session --fork --print-address=3 3>/tmp/fcitx-dbus.addr 2>/tmp/dbus.err || \
    dbus-daemon --session --fork --print-address >/tmp/fcitx-dbus.addr 2>>/tmp/dbus.err
fi
DBUS_ADDR=$(cat /tmp/fcitx-dbus.addr 2>/dev/null)
export DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR"
echo "dbus=$DBUS_ADDR"

pkill -f 'fcitx5 -d' 2>/dev/null || true
sleep 1
fcitx5 -r -d >/tmp/fcitx5.log 2>&1
sleep 5
echo "fcitx5_procs=$(pgrep -c fcitx5)"
echo "im=$(fcitx5-remote -n 2>&1)"
fcitx5-remote -o 2>&1 >/dev/null || true
echo "im_after_open=$(fcitx5-remote -n 2>&1)"
echo "state=$(fcitx5-remote 2>&1)"
echo "--- fcitx5.log（尾 10 行）---"
tail -10 /tmp/fcitx5.log 2>/dev/null
