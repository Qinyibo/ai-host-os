#!/usr/bin/env bash
# sway-ime-spike.sh —— 合成器换 sway（MIT/wlroots）+ fcitx5 中文输入 + 真多窗口
#
# 用法：bash tools/qemu-ci/sway-ime-spike.sh
# 前提：display VM（2223）在跑；宿主没有其它 QEMU（soak 期间勿跑）
#
# 判定三件：
#   1. sway 能在 pixman 下上屏（WLR_RENDERER=pixman）
#   2. 拼音输入：打 nihao → 出候选 → 选词上屏
#   3. 多窗口：sway 里同时存在 shell 窗口 + 业务窗口（真窗口，不是画中画）
#
# 全部以 ai-shell 用户跑（Chromium 沙箱要求非 root；sway/fcitx5 同用户才能连同一个 Wayland socket）
set -uo pipefail
source "$(dirname "$0")/lib.sh"

KEY="$WORK/hot/id_ed25519"
SSH_PORT="${DISPLAY_SSH_PORT:-2223}"
STATE="$WORK/run/sway-spike"
OUT="$REPO/docs/evidence"
mkdir -p "$STATE" "$OUT"
SSH="ssh -i $KEY -p $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR root@127.0.0.1"
QMP_SOCK="$WORK/run/display/qmp.sock"

shot() {
  python3 "$QCI/qmp-screendump.py" "$QMP_SOCK" "$STATE/shot.ppm" 20 >/dev/null 2>&1
  python3 "$QCI/ppm2png.py" "$STATE/shot.ppm" "$OUT/$1.png" >/dev/null 2>&1
  log "截图 $OUT/$1.png"
}

log "== 1) 装 sway + fcitx5（MIT + LGPL 独立包）"
$SSH 'DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      sway fcitx5 fcitx5-chinese-addons fcitx5-frontend-gtk3 dbus-x11 2>&1 | tail -3'

log "== 2) ai-shell 的 sway 配置"
$SSH 'mkdir -p /home/ai-shell/.config/sway
cat > /home/ai-shell/.config/sway/config <<EOF
output * bg #f5f3ea solid_color
exec dbus-run-session -- fcitx5 -d --replace
set \$mod Mod4
bindsym \$mod+q kill
default_border pixel 2
client.focused #355749 #355749 #ffffff #355749 #355749
EOF
mkdir -p /home/ai-shell/.config/fcitx5
cat > /home/ai-shell/.config/fcitx5/profile <<EOF
[Groups/0]
Name=Default
Default Layout=us
DefaultIM=pinyin

[Groups/0/Items/0]
Name=keyboard-us
Layout=

[Groups/0/Items/1]
Name=pinyin
Layout=

[GroupOrder]
0=Default
EOF
chown -R ai-shell:ai-shell /home/ai-shell/.config'

log "== 3) 起 sway（pixman）"
$SSH 'pkill -f cage 2>/dev/null; pkill -f "chromium-full" 2>/dev/null; pkill -f fcitx5 2>/dev/null; sleep 1
su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WLR_RENDERER=pixman WLR_DRM_DEVICES=/dev/dri/card0; \
  mkdir -p \$XDG_RUNTIME_DIR; chmod 700 \$XDG_RUNTIME_DIR; \
  setsid sway -c /home/ai-shell/.config/sway/config > /tmp/sway.log 2>&1 &"
sleep 8
tail -6 /tmp/sway.log
pgrep -c sway || true'
sleep 2
shot 01-sway-blank

log "== 4) sway 里开 shell（Chromium app，text-input-v3）"
$SSH 'source /run/ai-shell/sway-env 2>/dev/null || true
PORT=$(cat /run/ai-host/ui.port)
su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; \
  setsid /opt/chromium-full/chrome-linux/chrome --ozone-platform=wayland --enable-wayland-ime --disable-gpu \
  --app=http://127.0.0.1:$PORT/ --user-data-dir=/var/lib/ai-shell/sway-kiosk \
  --no-first-run --disable-session-crashed-bubble > /tmp/sway-chrome.log 2>&1 &"
sleep 10
ps -eo args | grep -c chromium-full || true'
shot 02-sway-shell

log "== 5) 多窗口：再开一个业务窗口"
$SSH 'su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; \
  setsid /opt/chromium-full/chrome-linux/chrome --ozone-platform=wayland --disable-gpu \
  --app=https://example.com --user-data-dir=/var/lib/ai-shell/sway-biz2 --no-first-run > /tmp/sway-biz.log 2>&1 &"
sleep 8
su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; swaymsg -t get_tree 2>/dev/null | grep -o \"\\\"name\\\": \\\"[^\\\"]*\\\"\" | head -8"'
shot 03-sway-two-windows

log "== 6) 拼音：打 nihao → 候选 → 选词"
python3 "$QCI/qmp-keys.py" "$QMP_SOCK" "nihao" >/dev/null 2>&1
sleep 2
shot 04-ime-candidates
python3 "$QCI/qmp-keys.py" "$QMP_SOCK" "1" >/dev/null 2>&1
sleep 2
shot 05-ime-committed

log "产物：$OUT/0{1..5}-*.png；日志 /tmp/sway.log /tmp/sway-chrome.log"
