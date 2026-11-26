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
# AI Host OS 桌面会话（sway + wlroots，MIT）
#
# 三层结构：
#   ① background 层：ai-desktop（壁纸 + 桌面图标，真桌面本体）
#   ② 应用窗口：平铺/浮动在背景层之上，带标题栏（default_border normal）
#   ③ 面板层：Chromium shell 页做成**浮动窗口**，收起是右下角「AI 胶囊」，展开成开始菜单
#
# 以前桌面就是一个全屏 Chromium toplevel，一开应用就被挤成一条 —— 这套配置就是修那个。

set $mod Mod4

# 壁纸由 ai-desktop（background 层）画；这里**不能再起 swaybg**：同层里 swaybg 压在上面，
# 实测留着 `output bg` 时 ai-desktop 的壁纸和图标全被盖住，截图只剩纯纸色。

# 应用窗口：要有窗口感（标题栏 + 纸色边框 + 间距），壁纸和图标不能被完全盖掉
default_border normal 3
default_floating_border normal 3
gaps inner 6
gaps outer 8
focus_follows_mouse no
font pango:OPPO Sans 10
client.focused          #d9cfb4 #f5f3ea #242424 #b9ad8e #d9cfb4
client.focused_inactive #e7e1d0 #f5f3ea #6f6a5f #ddd5c1 #e7e1d0
client.unfocused        #e7e1d0 #f5f3ea #6f6a5f #ddd5c1 #e7e1d0
client.urgent           #c76a4a #f5f3ea #ffffff #c76a4a #c76a4a

# ② 应用窗口默认浮动：桌面是「壁纸 + 图标」的本体，平铺一开应用就把桌面吃光
#    （实测平铺三窗时壁纸占比掉到 ~1.5%，Chief 的硬线是 >15%）。
#    默认 960×640 + 居中；三个常用应用再给级联错位，同时开时互相错开、谁都不把桌面整块盖死。
for_window [class=".*"] floating enable
for_window [class=".*"] resize set 960 640
for_window [class=".*"] move position center
# 级联位置一律靠右：桌面图标占左侧两列（x 34–262），三个窗口从 x≥320 起，图标和壁纸始终露出来
for_window [app_id="pcmanfm"] resize set 800 520, move absolute position 320 80
for_window [app_id="mpv"] resize set 800 520, move absolute position 380 180
for_window [app_id="ai.storyteller.artcraft-launcher"] resize set 800 520, move absolute position 440 260
# 平铺作为可选项保留：Super+t 解除所有窗口的浮动，sway 会重新平铺
bindsym $mod+t [class=".*"] floating disable

# 面板：Chromium app 窗口一律浮动、无边框，默认收起成右下角 420×64 的胶囊
# （必须排在最后：同一条命令以最后匹配的规则为准，否则会被上面的通用规则改回 960×640）。
# fullscreen disable 写在最前：全屏态下 resize set 完全无效（窗口会一直是 1280×800）。
# 运行时开合由 ai-panel.sh 做（同一套四步顺序），这里只负责 map 时的初始态。
for_window [app_id="chrome-.*"] fullscreen disable, floating enable, border none, resize set 420 64, move absolute position 848 728

# 指针：只对 QEMU 的虚拟指针关加速、1:1 跟随（CI 里按绝对像素点必须对得上）。
# 按设备名限定，不用 type:pointer 全局规则 —— 真机鼠标保持系统默认手感。
# 设备名来自 guest 内 `swaymsg -t get_inputs` 的实测 identifier：
#   Q35 + i8042 的 PS/2 鼠标被内核认成 VMMouse（VirtualPS/2 VMware VMMouse）；
#   显式给 usb-tablet 时是 QEMU Virtio Tablet。别的机器不匹配 → 保持默认。
input "VirtualPS/2 VMware VMMouse" accel_profile flat
input "VirtualPS/2 VMware VMMouse" pointer_accel 0
input "QEMU Virtio Tablet" accel_profile flat
input "QEMU Virtio Tablet" pointer_accel 0

# ③ 面板（① ai-desktop 由 ai-desktop.service 起：只有 root 能读 /run/ai-host/ui.token）
exec /usr/local/lib/ai-host/ai-shell-window.sh

# 快捷键：Super 或 F1 开合面板（面板是浮动窗口，这里直接调后端改几何）
bindsym $mod+F1 exec /usr/local/lib/ai-host/ai-panel.sh toggle
bindsym F1 exec /usr/local/lib/ai-host/ai-panel.sh toggle
bindsym --release Super_L exec /usr/local/lib/ai-host/ai-panel.sh toggle
EOF
chown -R ai-shell:ai-shell "$HOME/.config"

echo "ai-shell-kiosk: sway url=$URL renderer=$WLR_RENDERER drm=$WLR_DRM_DEVICES" >&2
exec sway -c "$HOME/.config/sway/config"
