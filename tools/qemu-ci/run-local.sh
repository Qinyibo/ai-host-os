#!/usr/bin/env bash
# run-local — 带窗口跑 demo 镜像（给人看、给人敲命令）
#
# 与 ci.sh 完全分开：不做断言、不自动关机、不收集指标。
#   bash run-local.sh            # 有 WSLg 就开 GTK 窗口
#   bash run-local.sh --vnc      # 用 VNC（GTK 起不来时）
#   bash run-local.sh --serial   # 只挂串口（无图形时排查用）
set -uo pipefail
source "$(dirname "$0")/lib.sh"

MODE="gtk"
for a in "$@"; do
  case "$a" in
    --vnc) MODE="vnc" ;;
    --serial) MODE="serial" ;;
    --rebuild) REBUILD=1 ;;
  esac
done

DEMO_IMG="$IMAGES/ai-host-os-demo.img"
if [ ! -f "$DEMO_IMG" ]; then
  log "没有 demo 镜像，先构建（约 2-3 分钟）"
  DEMO=1 bash "$QCI/build-image.sh" --demo >"$LOGS/demo-build.log" 2>&1 \
    || { tail -20 "$LOGS/demo-build.log" >&2; die "demo 镜像构建失败"; }
fi
[ -f "$DEMO_IMG" ] || die "缺少 $DEMO_IMG"

STATE="$WORK/run/local-demo"
mkdir -p "$STATE"
cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
# 写时复制：每次运行都基于干净的 demo 镜像，改动不落回镜像
rm -f "$STATE/disk.qcow2"
qemu-img create -q -f qcow2 -F raw -b "$DEMO_IMG" "$STATE/disk.qcow2"

SERIAL="$STATE/serial.log"
QMP="$STATE/qmp.sock"
rm -f "$QMP"; : >"$SERIAL"

DISPLAY_ARGS=()
if [ "$MODE" = "gtk" ]; then
  if [ -d /mnt/wslg ]; then
    export DISPLAY="${DISPLAY:-:0}"
    log "WSLg 可用（DISPLAY=$DISPLAY），开 GTK 窗口"
    DISPLAY_ARGS=(-display gtk,gl=off -device usb-tablet)
    [ -z "${WAYLAND_DISPLAY:-}" ] && [ -S "/mnt/wslg/runtime-dir/wayland-0" ] && \
      export WAYLAND_DISPLAY=/mnt/wslg/runtime-dir/wayland-0
  elif [ -n "${DISPLAY:-}" ]; then
    log "X11 可用（DISPLAY=$DISPLAY），开 GTK 窗口"
    DISPLAY_ARGS=(-display gtk,gl=off -device usb-tablet)
  else
    log "没有图形环境，退回 VNC"
    MODE="vnc"
  fi
fi
if [ "$MODE" = "vnc" ]; then
  DISPLAY_ARGS=(-vnc 127.0.0.1:5901 -device usb-tablet)
  log "VNC 模式：Windows 上用 TigerVNC/RealVNC 连 127.0.0.1:5901（WSL2 需端口转发或从 Windows 直接连）"
fi
if [ "$MODE" = "serial" ]; then
  DISPLAY_ARGS=(-display none)
fi

log "启动 demo（4GB / KVM / 1280x800）；关窗口不会关机，guest 里执行 poweroff 退出"
qemu-system-x86_64 \
  -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
  -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2,cache=writeback \
  -device virtio-vga \
  -usb -device usb-kbd \
  "${DISPLAY_ARGS[@]}" \
  -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
  -chardev "file,id=ser0,path=$SERIAL" -serial chardev:ser0 \
  -qmp "unix:$QMP,server=on,wait=off"
