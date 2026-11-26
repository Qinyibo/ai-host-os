#!/usr/bin/env bash
# ui-shots.sh —— 开始菜单 / 桌面图标 的验收截图（跑在一台 demo VM 上）
#   bash tools/qemu-ci/ui-shots.sh          # 起 VM + 注入 + 出四张图
#   bash tools/qemu-ci/ui-shots.sh --boot   # 只起 VM + 注入（调试）
set -uo pipefail
source "$(dirname "$0")/lib.sh"

STATE="$WORK/run/ui"
OUT="$REPO/docs/evidence/ui"
KEY="$WORK/hot/id_ed25519"
PORT="${UI_SSH_PORT:-2224}"
IMG="$IMAGES/ai-host-os-demo.img"
CHROME=/opt/chromium-full/chrome-linux/chrome
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"
mkdir -p "$STATE" "$OUT"

scp_put() { for _ in 1 2 3; do $SCP "$@" >/dev/null 2>&1 && return 0; sleep 1; done; log "scp 失败：$1"; return 1; }
ssh_run() { local c="$1" o; for _ in 1 2 3; do o=$($SSH "$c" 2>&1) && { printf '%s\n' "$o"; return 0; }; sleep 1; done; printf '%s\n' "$o"; return 0; }

if [ "${1:-}" != "--no-boot" ]; then
  pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null
  sleep 1
  [ -f "$IMG" ] || die "没有 demo 镜像 $IMG"
  rm -f "$STATE/disk.qcow2" "$STATE/data.img" "$STATE/qmp.sock" "$STATE/serial.log"
  cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
  qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
  truncate -s 8G "$STATE/data.img"
  log "启动 VM（ssh $PORT）"
  setsid nohup qemu-system-x86_64 \
    -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
    -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
    -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 \
    -drive file="$STATE/data.img",if=virtio,format=raw \
    -vga none -device virtio-gpu-pci -device virtio-rng-pci -device virtio-tablet-pci \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22" -device virtio-net-pci,netdev=n0 \
    -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
    -qmp "unix:$QMP,server=on,wait=off" -display none -no-reboot 9>&- >"$STATE/qemu.out" 2>&1 &
  for _ in $(seq 1 70); do $SSH true 2>/dev/null && { log "VM 就绪"; break; }; sleep 1; done
  $SSH true 2>/dev/null || die "VM 未就绪，见 $STATE/serial.log"

  log "注入 ai-fused + ui + kiosk"
  scp_put "$WORK/artifacts/rust-target/release/ai-fused" root@127.0.0.1:/usr/local/bin/ai-fused.new
  $SSH 'mkdir -p /usr/share/ai-host/ui /usr/local/lib/ai-host' >/dev/null 2>&1
  scp_put -r "$REPO/os-image/ui/." root@127.0.0.1:/usr/share/ai-host/ui/
  for f in ai-shell-kiosk.sh ai-shell-window.sh; do
    scp_put "$REPO/os-image/bin/$f" root@127.0.0.1:/usr/local/lib/ai-host/$f
  done
  scp_put "$REPO/os-image/bin/ai-shot.sh" root@127.0.0.1:/usr/local/bin/ai-shot.sh
  ssh_run 'mv -f /usr/local/bin/ai-fused.new /usr/local/bin/ai-fused; chmod 755 /usr/local/bin/ai-fused /usr/local/bin/ai-shot.sh /usr/local/lib/ai-host/*.sh
    id ai-shell >/dev/null 2>&1 || useradd -r -M -d /var/lib/ai-shell -s /usr/sbin/nologin ai-shell
    for g in video render input _seatd seatd; do getent group "$g" >/dev/null 2>&1 && usermod -aG "$g" ai-shell || true; done
    mkdir -p /var/lib/ai-shell /run/ai-shell; chown ai-shell:ai-shell /var/lib/ai-shell /run/ai-shell
    command -v grim >/dev/null 2>&1 || DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends grim >/tmp/grim.log 2>&1 || true
    command -v seatd >/dev/null 2>&1 || DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends seatd >/tmp/seatd.log 2>&1 || true
    # 时区：VM 默认是 UTC，桌面时钟会差 8 小时（回归过一次，固定在这里设）
    ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime 2>/dev/null || true
    echo Asia/Shanghai > /etc/timezone 2>/dev/null || true
    timedatectl set-timezone Asia/Shanghai 2>/dev/null || true
    systemctl enable --now seatd 2>/dev/null || true
    systemctl stop ai-shell-kiosk 2>/dev/null || true
    systemctl stop ai-fused; umount -l /work 2>/dev/null; umount -l /ai 2>/dev/null; systemctl start ai-fused
    systemctl daemon-reload; systemctl restart ai-browserd 2>/dev/null || true
    for i in $(seq 1 60); do [ -s /run/ai-host/ui.port ] && break; sleep 1; done
    echo ui_port=$(cat /run/ai-host/ui.port 2>/dev/null) fused=$(systemctl is-active ai-fused)'
fi

log "已装应用（真扫 /usr/share/applications）"
ssh_run 'ls /usr/share/applications/*.desktop 2>/dev/null | wc -l; ls /usr/share/applications/*.desktop 2>/dev/null | head -12'

if [ "${1:-}" = "--boot" ]; then log "只起 VM，停在这里"; exit 0; fi
