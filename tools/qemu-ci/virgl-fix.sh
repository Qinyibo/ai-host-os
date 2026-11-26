#!/usr/bin/env bash
# virgl-fix.sh —— 上一轮问题：没有 card0（只有 card1）、/run/ai-shell 未建、缺 mesa-utils/vulkaninfo
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/virgl"
KEY="$WORK/hot/id_ed25519"
PORT="${VIRGL_SSH_PORT:-2225}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"

cat > "$STATE/fix.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }
echo "==0) 补工具（60s 上限）=="
timeout 60 env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  mesa-utils mesa-utils-bin vulkan-tools libegl-mesa0 libgles2 2>&1 | tail -3 || echo "apt 失败/超时"

echo "==1) 运行目录 =="
mkdir -p /run/ai-shell /var/lib/ai-shell
id ai-shell >/dev/null 2>&1 || useradd -r -M -d /var/lib/ai-shell -s /usr/sbin/nologin ai-shell
for g in video render input _seatd seatd; do getent group "$g" >/dev/null 2>&1 && usermod -aG "$g" ai-shell || true; done
chown ai-shell:ai-shell /run/ai-shell /var/lib/ai-shell
ls -ld /run/ai-shell /dev/dri/*
command -v seatd >/dev/null && { systemctl start seatd 2>/dev/null || seatd -g seat 2>/dev/null & sleep 1; }

echo "==2) GL/EGL 渲染器 =="
(eglinfo -B 2>&1 || eglinfo 2>&1) | grep -i -e "renderer" -e "vendor" -e "OpenGL version" -e "EGL version" | head -10
glxinfo -B 2>&1 | grep -i -e "renderer" -e "OpenGL version" -e "device" | head -6
vulkaninfo --summary 2>&1 | grep -i -e "deviceName" -e "driverName" -e "apiVersion" -e "ERROR" | head -8

echo "==3) sway 用 GL 渲染（card1 = virtio-pci）=="
pkill -f sway 2>/dev/null; sleep 1
mkdir -p /home/ai-shell/.config/sway
printf 'output * bg #f5f3ea solid_color\ndefault_border pixel 2\n' > /home/ai-shell/.config/sway/config
chown -R ai-shell:ai-shell /home/ai-shell/.config
AS "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell LIBSEAT_BACKEND=seatd WLR_DRM_DEVICES=/dev/dri/card1 WLR_LIBINPUT_NO_DEVICES=1; setsid sway -c /home/ai-shell/.config/sway/config > /tmp/sway-gl.log 2>&1 &"
sleep 9
echo "sway=$(pgrep -xc sway)"
grep -i -e "renderer" -e "gl" -e "egl" -e "error" -e "fail" /tmp/sway-gl.log 2>/dev/null | head -12
ls /run/ai-shell/ 2>/dev/null | head -4
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/fix.sh" root@127.0.0.1:/tmp/fix.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] || { log "scp 失败"; exit 1; }
$SSH 'bash /tmp/fix.sh' 2>&1 | sed 's/^/  /'

log "截图（QMP）"
python3 "$QCI/qmp-screendump.py" "$QMP" "$STATE/gl.ppm" 20 >/dev/null 2>&1
python3 "$QCI/ppm2png.py" "$STATE/gl.ppm" "$STATE/01-gl-desktop.png" >/dev/null 2>&1
[ -s "$STATE/01-gl-desktop.png" ] && python3 "$QCI/pixel-stats.py" "$STATE/01-gl-desktop.png" || log "QMP 截图没产出（egl-headless 常见）"
