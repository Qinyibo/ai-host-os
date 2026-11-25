#!/usr/bin/env bash
# display-spike.sh —— 图形路径独立 VM（不碰无头 CI）
# 用法: bash display-spike.sh [--stop] [--restart]
# 特性：virtio-gpu-pci + QMP socket + ssh 转发 2223，供 A/B/C 三步验证与截图
set -uo pipefail
source "$(dirname "$0")/lib.sh"

IMG="${DISPLAY_IMG:-$IMAGES/ai-host-os-hot.img}"
STATE="$WORK/run/display"
KEY="$WORK/hot/id_ed25519"
SSH_PORT="${DISPLAY_SSH_PORT:-2223}"
DATA="$STATE/data.img"

mkdir -p "$STATE"

stop_vm() {
  [ -f "$STATE/qemu.pid" ] && kill "$(cat "$STATE/qemu.pid")" 2>/dev/null
  rm -f "$STATE/qemu.pid"
  log "display VM 已停止"
}

start_vm() {
  [ -f "$IMG" ] || die "没有镜像: $IMG"
  # GL 变体：virtio-gpu 带 virgl（宿主 WSLg 有 /dev/dri），给 wlroots 提供 GLES2；
  # 无 GL 变体：virtio-gpu-pci 纯 KMS（只能 fb/软件写屏）
  if [ "${DISPLAY_GL:-0}" = "1" ]; then
    GL_ARGS="-display egl-headless -device virtio-gpu-gl-pci"
  else
    GL_ARGS="-display none -device virtio-gpu-pci"
  fi
  log "启动 display VM（virtio-gpu-pci, gl=${DISPLAY_GL:-0}）"
  cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
  qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
  [ -f "$DATA" ] || truncate -s 8G "$DATA"
  setsid nohup qemu-system-x86_64 \
    -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
    -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
    -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 \
    -drive file="$DATA",if=virtio,format=raw \
    ${GL_ARGS} -device virtio-rng-pci \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22" -device virtio-net-pci,netdev=n0 \
    -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
    -qmp "unix:$STATE/qmp.sock,server=on,wait=off" \
    -display none -no-reboot \
    >"$STATE/qemu.out" 2>&1 &
  echo $! >"$STATE/qemu.pid"
  for _ in $(seq 1 120); do
    ssh -i "$KEY" -p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o ConnectTimeout=3 -o LogLevel=ERROR root@127.0.0.1 true 2>/dev/null && { log "display VM 就绪（ssh $SSH_PORT）"; return 0; }
    sleep 1
  done
  die "display VM 未在 120s 内就绪，见 $STATE/serial.log"
}

case "${1:-}" in
  --stop) stop_vm ;;
  --restart) stop_vm; start_vm ;;
  *) if [ -f "$STATE/qemu.pid" ] && kill -0 "$(cat "$STATE/qemu.pid")" 2>/dev/null; then log "已在运行"; else start_vm; fi ;;
esac
