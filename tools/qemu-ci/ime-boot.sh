#!/usr/bin/env bash
# ime-boot.sh —— 起一台 demo VM 并把它留在后台，专供中文输入法定位（30 分钟上限用）
# 用法: bash tools/qemu-ci/ime-boot.sh     # 起 VM + sway + fcitx5，打印现场
#       bash tools/qemu-ci/ime-boot.sh --stop
set -uo pipefail
source "$(dirname "$0")/lib.sh"

STATE="$WORK/run/ime"
KEY="$WORK/hot/id_ed25519"
PORT="${IME_SSH_PORT:-2224}"
IMG="$IMAGES/ai-host-os-demo.img"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
QMP="$STATE/qmp.sock"

if [ "${1:-}" = "--stop" ]; then
  pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null
  sleep 2
  log "已停止 ime VM"
  exit 0
fi

mkdir -p "$STATE"
pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null
sleep 1
rm -f "$STATE/disk.qcow2" "$STATE/data.img" "$STATE/qmp.sock" "$STATE/serial.log"
cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
truncate -s 8G "$STATE/data.img"
setsid nohup qemu-system-x86_64 \
  -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
  -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 \
  -drive file="$STATE/data.img",if=virtio,format=raw \
  -vga none -device virtio-gpu-pci -device virtio-rng-pci \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22" -device virtio-net-pci,netdev=n0 \
  -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
  -qmp "unix:$QMP,server=on,wait=off" -display none -no-reboot 9>&- >"$STATE/qemu.out" 2>&1 &
log "VM 启动中（ssh $PORT）"
for _ in $(seq 1 70); do $SSH true 2>/dev/null && { log "VM 就绪"; break; }; sleep 1; done
if ! $SSH true 2>/dev/null; then
  pub="$(cat "$KEY.pub")"
  python3 "$QCI/qmp-keys.py" "$QMP" x >/dev/null 2>&1 || true
  log "ssh 未就绪，见 $STATE/serial.log"
  exit 1
fi

log "现场：镜像里有哪些输入法/演示程序"
$SSH 'echo "--- fcitx5 ---"; command -v fcitx5 fcitx5-remote; dpkg -l | grep -c fcitx5
echo "--- gtk demos ---"; command -v gtk3-demo gtk4-demo zenity 2>/dev/null
echo "--- gtk im 模块 ---"; ls /usr/lib/x86_64-linux-gnu/gtk-3.0/*/immodules/ 2>/dev/null | head -5
echo "--- chromium ---"; ls -l /opt/chromium-full/chrome-linux/chrome 2>/dev/null | head -1'

log "起 sway + fcitx5（ai-shell）"
$SSH 'pkill -f sway 2>/dev/null; pkill -f fcitx5 2>/dev/null; sleep 1
mkdir -p /home/ai-shell/.config/sway /home/ai-shell/.config/fcitx5
cat > /home/ai-shell/.config/sway/config <<EOF
output * bg #f5f3ea solid_color
set \$mod Mod4
bindsym \$mod+q kill
default_border pixel 2
EOF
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
chown -R ai-shell:ai-shell /home/ai-shell/.config
su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WLR_RENDERER=pixman WLR_DRM_DEVICES=/dev/dri/card0 LIBSEAT_BACKEND=seatd WLR_LIBINPUT_NO_DEVICES=1; mkdir -p \$XDG_RUNTIME_DIR; setsid sway -c /home/ai-shell/.config/sway/config > /tmp/sway.log 2>&1 &"
sleep 8
echo "sway=$(pgrep -xc sway)"
su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; setsid dbus-run-session -- fcitx5 -d --replace > /tmp/fcitx5.log 2>&1 &"
sleep 4
echo "fcitx5=$(pgrep -xc fcitx5)"
su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; wayland-info 2>/dev/null | grep -E \"zwp_text_input_manager_v3|zwp_input_method_manager_v2|zwp_virtual_keyboard\""
ls /run/ai-shell/ | head -5'
log "VM 留着后台跑（停止：bash tools/qemu-ci/ime-boot.sh --stop）"
