#!/usr/bin/env bash
# virgl-check.sh —— 验证 virtio-vga-gl + -display egl-headless 能否真的进 GL 路径（sway 用 GL 渲染）
set -uo pipefail
source "$(dirname "$0")/lib.sh"

STATE="$WORK/run/virgl"
KEY="$WORK/hot/id_ed25519"
PORT="${VIRGL_SSH_PORT:-2225}"
IMG="$IMAGES/ai-host-os-demo.img"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"

if [ "${1:-}" = "--stop" ]; then
  pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null
  log "已停止 virgl VM"; exit 0
fi

mkdir -p "$STATE"
pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null
sleep 1
rm -f "$STATE/disk.qcow2" "$STATE/data.img" "$STATE/qmp.sock" "$STATE/serial.log"
cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
truncate -s 8G "$STATE/data.img"
log "启动 virgl VM（-display egl-headless -device virtio-vga-gl，ssh $PORT）"
setsid nohup qemu-system-x86_64 \
  -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
  -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 \
  -drive file="$STATE/data.img",if=virtio,format=raw \
  -display egl-headless -device virtio-vga-gl -device virtio-rng-pci \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22" -device virtio-net-pci,netdev=n0 \
  -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
  -qmp "unix:$QMP,server=on,wait=off" -no-reboot 9>&- >"$STATE/qemu.out" 2>&1 &
for _ in $(seq 1 70); do $SSH true 2>/dev/null && { log "VM 就绪"; break; }; sleep 1; done
$SSH true 2>/dev/null || { log "ssh 未就绪，见 $STATE/serial.log / qemu.out"; tail -5 "$STATE/qemu.out"; exit 1; }

cat > "$STATE/probe.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }
echo "==1) DRM 设备 / 驱动=="
ls -l /dev/dri/ 2>/dev/null
cat /sys/class/drm/card*/device/uevent 2>/dev/null | grep -e DRIVER -e PCI_ID | head -6
echo "==2) GL / EGL 渲染器=="
command -v eglinfo glxinfo vulkaninfo 2>/dev/null
(eglinfo -B 2>/dev/null || eglinfo 2>/dev/null) | grep -i -e "renderer" -e "vendor" -e "OpenGL version" -e "EGL version" | head -8
glxinfo -B 2>/dev/null | grep -i -e "renderer" -e "OpenGL version" -e "Device" | head -6
vulkaninfo --summary 2>/dev/null | grep -i -e "deviceName" -e "driverName" -e "apiVersion" | head -8
echo "==3) mesa 包=="
dpkg -l 2>/dev/null | grep -E "mesa-vulkan|libgl1-mesa-dri|virgl" | awk '{print $2, $3}' | head -6
echo "==4) sway(GL) 启动 =="
pkill -f sway 2>/dev/null; sleep 1
mkdir -p /home/ai-shell/.config/sway
cat > /home/ai-shell/.config/sway/config <<'EOF'
output * bg #f5f3ea solid_color
default_border pixel 2
EOF
chown -R ai-shell:ai-shell /home/ai-shell/.config
AS "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell LIBSEAT_BACKEND=seatd WLR_DRM_DEVICES=/dev/dri/card0 WLR_LIBINPUT_NO_DEVICES=1; mkdir -p \$XDG_RUNTIME_DIR; setsid sway -c /home/ai-shell/.config/sway/config > /tmp/sway-gl.log 2>&1 &"
sleep 8
echo "sway=$(pgrep -xc sway)"
grep -i -e "renderer" -e "GL" -e "EGL" -e "failed" /tmp/sway-gl.log 2>/dev/null | head -8
ls /run/ai-shell/ 2>/dev/null | head -4
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/probe.sh" root@127.0.0.1:/tmp/probe.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] || { log "scp 失败"; exit 1; }
log "guest 侧探测"
$SSH 'bash /tmp/probe.sh' 2>&1 | sed 's/^/  /'

log "截图（QMP；virtio-vga-gl 下扫描输出应可读）"
python3 "$QCI/qmp-screendump.py" "$QMP" "$STATE/gl.ppm" 20 >/dev/null 2>&1
python3 "$QCI/ppm2png.py" "$STATE/gl.ppm" "$STATE/01-gl-desktop.png" >/dev/null 2>&1
python3 "$QCI/pixel-stats.py" "$STATE/01-gl-desktop.png" 2>&1 | sed 's/^/  /'
log "产物 $STATE/01-gl-desktop.png（对比：pixman 桌面幕 distinct=3331–3338）"
