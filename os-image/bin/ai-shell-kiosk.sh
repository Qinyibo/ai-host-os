#!/bin/bash
# ai-shell-kiosk.sh —— 桌面 shell 上屏（cage + Chromium app 模式）
#
# 三条硬约束（对应 CI 断言）：
#   1. 不带 --no-sandbox：本进程由 ai-shell 用户运行（ai-shell-kiosk.service User=），
#      Chromium userns 沙箱正常启用；root 下根本不允许启动。
#   2. kiosk / app 模式：没有标签栏、地址栏、崩溃气泡、信息条。
#   3. URL 里没有 token：ai-fused 首屏把 token 注入页面，页面搬进 sessionStorage，
#      之后全走 X-Ai-Token 头；地址栏里永远只是 http://127.0.0.1:<port>/
set -u

PORT_FILE=/run/ai-host/ui.port
CHROME=/opt/chromium-full/chrome-linux/chrome
PROFILE=/var/lib/ai-shell/kiosk

for _ in $(seq 1 120); do
  [ -s "$PORT_FILE" ] && break
  sleep 0.5
done
[ -s "$PORT_FILE" ] || { echo "ai-shell-kiosk: 等不到 $PORT_FILE" >&2; exit 1; }
PORT=$(tr -dc '0-9' < "$PORT_FILE")
[ -n "$PORT" ] || { echo "ai-shell-kiosk: ui.port 为空" >&2; exit 1; }
URL="http://127.0.0.1:${PORT}/"

export HOME=/var/lib/ai-shell
# 完整 Chromium 需要 GTK3/Vulkan（headless_shell 不需要，所以基础 rootfs 没装）
export LD_LIBRARY_PATH="/usr/local/lib/ai-host/kiosk-libs${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export XDG_RUNTIME_DIR=/run/ai-shell
# Playwright 版 Chromium 没带 Google API key，会顶一条 "Google API keys are missing"
# 信息条；给它占位值即可彻底消掉（桌面不能出现任何浏览器提示条）
export GOOGLE_API_KEY=no
export GOOGLE_DEFAULT_CLIENT_ID=no
export GOOGLE_DEFAULT_CLIENT_SECRET=no
mkdir -p "$XDG_RUNTIME_DIR" "$PROFILE"
chmod 700 "$XDG_RUNTIME_DIR"
chown -R ai-shell:ai-shell "$XDG_RUNTIME_DIR" "$PROFILE" 2>/dev/null || true

# QEMU 里没有 GL：wlroots 只能走 pixman 软件渲染器（选它的是 WLR_RENDERER，
# WLR_RENDERER_ALLOW_SOFTWARE 只是"允许"）；真机有 GPU 时换回默认 GLES2。
export WLR_RENDERER="${WLR_RENDERER:-pixman}"
if [ -z "${WLR_DRM_DEVICES:-}" ]; then
  for dev in /dev/dri/card0 /dev/dri/card1; do
    [ -e "$dev" ] && { export WLR_DRM_DEVICES="$dev"; break; }
  done
fi

echo "ai-shell-kiosk: url=$URL renderer=$WLR_RENDERER drm=${WLR_DRM_DEVICES:-auto}" >&2
exec cage -- "$CHROME" \
  --ozone-platform=wayland --disable-gpu \
  --app="$URL" \
  --user-data-dir="$PROFILE" \
  --no-first-run --no-default-browser-check \
  --disable-session-crashed-bubble --hide-scrollbars --disable-infobars \
  --disable-component-update --disable-background-networking \
  --noerrdialogs --disable-features=Translate,MediaRouter
