#!/bin/bash
# ai-shell-kiosk.sh —— 桌面会话：sway（pixman）+ Chromium app 窗口
#
# 三条硬约束（对应 CI 断言）：
#   1. 不带 --no-sandbox：由 ai-shell 用户运行（userns 沙箱），root 下不启动
#   2. 屏幕上只有我们的界面：sway 里一个 --app 窗口（无标签栏/地址栏/警告条）
#   3. URL 里没有 token：ai-fused 首屏注入，页面搬到 sessionStorage，之后走 X-Ai-Token
#
# 起不来就退出（非 0），systemd 重试；tty1 console 作为兜底仍在。
set -u

PORT_FILE=/run/ai-host/ui.port
CHROME=/opt/chromium-full/chrome-linux/chrome
PROFILE=/var/lib/ai-shell/kiosk
SESSION_DIR=/run/ai-shell

for _ in $(seq 1 120); do
  [ -s "$PORT_FILE" ] && break
  sleep 0.5
done
[ -s "$PORT_FILE" ] || { echo "ai-shell-kiosk: 等不到 $PORT_FILE" >&2; exit 1; }
PORT=$(tr -dc '0-9' < "$PORT_FILE")
[ -n "$PORT" ] || { echo "ai-shell-kiosk: ui.port 为空" >&2; exit 1; }
URL="http://127.0.0.1:${PORT}/?desktop=1"

export HOME=/var/lib/ai-shell
export XDG_RUNTIME_DIR="$SESSION_DIR"
export XDG_SESSION_TYPE=wayland
export TZ=Asia/Shanghai
export LD_LIBRARY_PATH="/usr/local/lib/ai-host/kiosk-libs${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
# Playwright 版 Chromium 没带 Google API key，会顶一条信息条；给占位值消掉
export GOOGLE_API_KEY=no
export GOOGLE_DEFAULT_CLIENT_ID=no
export GOOGLE_DEFAULT_CLIENT_SECRET=no

rm -rf "$PROFILE"   # 桌面 shell 不需要持久 profile；避免旧页面/旧 token 缓存
mkdir -p "$XDG_RUNTIME_DIR" "$PROFILE" "$HOME/.config/sway"
chmod 700 "$XDG_RUNTIME_DIR"
chown -R ai-shell:ai-shell "$XDG_RUNTIME_DIR" "$PROFILE" 2>/dev/null || true

# QEMU 里没有 GL：wlroots 只能 pixman；真机有 GPU 时改回默认 GLES2
export WLR_RENDERER="${WLR_RENDERER:-pixman}"
export LIBSEAT_BACKEND="${LIBSEAT_BACKEND:-seatd}"
# 没有输入设备时也能起（QEMU 只给键盘时避免 libinput 阻塞）
: "${WLR_LIBINPUT_NO_DEVICES:=1}"; export WLR_LIBINPUT_NO_DEVICES

if [ -z "${WLR_DRM_DEVICES:-}" ]; then
  for dev in /dev/dri/card0 /dev/dri/card1; do
    [ -e "$dev" ] && { export WLR_DRM_DEVICES="$dev"; break; }
  done
fi
[ -n "${WLR_DRM_DEVICES:-}" ] || { echo "ai-shell-kiosk: 没有 DRM 设备" >&2; exit 1; }

cat > "$HOME/.config/sway/config" <<'EOF'
output * bg #f5f3ea solid_color
default_border none
gaps inner 0
exec /usr/local/lib/ai-host/ai-shell-window.sh
EOF
chown -R ai-shell:ai-shell "$HOME/.config"

echo "ai-shell-kiosk: sway url=$URL renderer=$WLR_RENDERER drm=$WLR_DRM_DEVICES" >&2
exec sway -c "$HOME/.config/sway/config"
