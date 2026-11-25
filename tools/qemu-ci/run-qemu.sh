#!/usr/bin/env bash
# 启动 4GB QEMU（OVMF + 虚拟磁盘），抓串口日志 / 截屏 / 指标。
#
# 运行时状态（磁盘 overlay、OVMF_VARS、串口日志、QMP socket）放在 Linux 原生文件系统
# $WORK/run/<run-id>/：/mnt/d 是 drvfs，不支持 unix socket，qcow2 也慢。
# 结束后把证据回传到 <out-dir>（默认仓库 out/<run-id>/）。
#
# 用法: run-qemu.sh <out-dir> [memory_mb]
set -euo pipefail
source "$(dirname "$0")/lib.sh"

OUTDIR="${1:?用法: run-qemu.sh <out-dir> [memory_mb]}"
MEM_MB="${2:-4096}"
RUN_ID="$(basename "$OUTDIR")"
STATE="$WORK/run/$RUN_ID"
mkdir -p "$OUTDIR" "$STATE"

need qemu-system-x86_64
[ -f "$DISK_IMG" ] || die "磁盘镜像不存在: $DISK_IMG（先跑 build-image.sh）"

OVMF_CODE=/usr/share/OVMF/OVMF_CODE_4M.fd
OVMF_VARS_SRC=/usr/share/OVMF/OVMF_VARS_4M.fd
[ -f "$OVMF_CODE" ] || die "缺少 OVMF: $OVMF_CODE"
[ -f "$OVMF_VARS_SRC" ] || die "缺少 OVMF_VARS: $OVMF_VARS_SRC"

cp -f "$OVMF_VARS_SRC" "$STATE/OVMF_VARS.fd"

# 写入隔离：qcow2 overlay，原始镜像保持干净可复用
OVERLAY="$STATE/disk.qcow2"
rm -f "$OVERLAY"
qemu-img create -q -f qcow2 -F raw -b "$DISK_IMG" "$OVERLAY"

ACCEL="tcg"
CPU_ARGS=(-cpu max)
BOOT_TIMEOUT=900
if [ -w /dev/kvm ]; then
  ACCEL="kvm"
  CPU_ARGS=(-cpu host)
  # 真实 KVM 冷启 ~20s；这里给足余量，避免慢机/慢 IO 时把"还没就绪"误判成失败
  BOOT_TIMEOUT="${BOOT_TIMEOUT_KVM:-600}"
fi

# D 阶段：btrfs 数据卷（独立第二块盘，root 保持 ext4）
# 每次起 VM 都是**全新空盘**：上一轮的 /var/lib/ai-host、快照、qgroup 用量不能带进来，
# 否则「快照增量≈0」「qgroup ENOSPC」这类断言会假失败。
DATA_IMG="${DATA_IMG:-$STATE/data.img}"
rm -f "$DATA_IMG"
truncate -s "${DATA_IMG_SIZE:-8G}" "$DATA_IMG"
log "数据盘：$DATA_IMG（全新稀疏 $(du -h --apparent-size "$DATA_IMG" | cut -f1)）"

SERIAL="$STATE/serial.log"
QMP="$STATE/qmp.sock"
: >"$SERIAL"
rm -f "$QMP"

QEMU_CMD=(
  qemu-system-x86_64
  -machine "q35,accel=$ACCEL"
  "${CPU_ARGS[@]}"
  -m "$MEM_MB"
  -smp 2
  -drive "if=pflash,format=raw,unit=0,readonly=on,file=$OVMF_CODE"
  -drive "if=pflash,format=raw,unit=1,file=$STATE/OVMF_VARS.fd"
  -drive "file=$OVERLAY,if=virtio,format=qcow2,cache=writeback"
  -drive "file=$DATA_IMG,if=virtio,format=raw,cache=writeback"
  -device virtio-vga
  -device virtio-rng-pci
  -netdev user,id=net0
  -device virtio-net-pci,netdev=net0
  -chardev "file,id=ser0,path=$SERIAL"
  -serial chardev:ser0
  -qmp "unix:$QMP,server=on,wait=off"
  -display none
  -no-reboot
)

# host → guest 控制面：guest 没有 fw_cfg，也没有其它 env 通道，
# 用一个 4KB 只读小盘传 KEY=VALUE（collect.sh / ai-data-init.sh 扫 size≤64 扇区的 vd* 读）。
CTL="$STATE/ci-control.raw"
{
  printf 'MEMDIST=%s\n' "${MEMDIST:-0}"
  printf 'AI_DATA_QGROUP=%s\n' "${AI_DATA_QGROUP:-1}"
} >"$CTL"
truncate -s 4096 "$CTL"
QEMU_CMD+=(-drive "file=$CTL,if=virtio,format=raw,readonly=on")

printf '%q ' "${QEMU_CMD[@]}" >"$OUTDIR/qemu.cmd.txt"
printf '\n' >>"$OUTDIR/qemu.cmd.txt"

log "启动 QEMU (accel=$ACCEL, mem=${MEM_MB}MB) run=$RUN_ID"
T0=$(date +%s.%N)
"${QEMU_CMD[@]}" >"$STATE/qemu.stdout.log" 2>&1 &
QEMU_PID=$!
echo "$QEMU_PID" >"$STATE/qemu.pid"

kill_qemu() {
  set +e
  [ -n "${QEMU_PID:-}" ] && kill "$QEMU_PID" 2>/dev/null
  wait "$QEMU_PID" 2>/dev/null
}
trap kill_qemu EXIT

READY=0
DEADLINE=$(( $(date +%s) + BOOT_TIMEOUT ))
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
  if grep -q '===AI_CI_READY===' "$SERIAL" 2>/dev/null; then READY=1; break; fi
  if ! kill -0 "$QEMU_PID" 2>/dev/null; then break; fi
  sleep 0.5
done
T_READY=$(date +%s.%N)

if [ "$READY" = "1" ]; then
  log "guest 就绪（宿主计时 $(awk -v a="$T0" -v b="$T_READY" 'BEGIN{printf "%.1f", b-a}')s），截屏"
  sleep 1
  python3 "$QCI/qmp-screendump.py" "$QMP" "$STATE/screen.ppm" 20 >>"$STATE/qemu.stdout.log" 2>&1 \
    && python3 "$QCI/ppm2png.py" "$STATE/screen.ppm" "$STATE/screen.png" >>"$STATE/qemu.stdout.log" 2>&1 \
    || log "截屏失败（非致命，见 qemu.stdout.log）"
else
  log "等待 guest 就绪超时或 QEMU 提前退出"
  tail -20 "$SERIAL" >&2 || true
  tail -10 "$STATE/qemu.stdout.log" >&2 || true
fi

log "等待 guest 自动关机"
for _ in $(seq 1 1200); do kill -0 "$QEMU_PID" 2>/dev/null || break; sleep 0.5; done
if kill -0 "$QEMU_PID" 2>/dev/null; then kill_qemu; fi
trap - EXIT

WALL_TO_READY=$(awk -v a="$T0" -v b="$T_READY" 'BEGIN{printf "%.1f", b-a}')
cat >"$OUTDIR/qemu-meta.json" <<EOF
{"accel":"$ACCEL","mem_mb":$MEM_MB,"smp":2,"ready":$READY,"wall_to_ready_s":$WALL_TO_READY,"run_id":"$RUN_ID"}
EOF

# 证据回传
cp -f "$SERIAL" "$OUTDIR/serial.log"
[ -f "$STATE/screen.png" ] && cp -f "$STATE/screen.png" "$OUTDIR/screen.png"
[ -f "$STATE/screen.ppm" ] && cp -f "$STATE/screen.ppm" "$OUTDIR/screen.ppm"
cp -f "$STATE/qemu.stdout.log" "$OUTDIR/qemu.stdout.log"
if [ -f "$STATE/disk.qcow2" ] && [ "$(stat -c %s "$STATE/disk.qcow2")" -lt 100000000 ]; then
  cp -f "$STATE/disk.qcow2" "$OUTDIR/disk-overlay.qcow2" 2>/dev/null || true
fi

log "完成：ready=$READY wall_to_ready=${WALL_TO_READY}s"
[ "$READY" = "1" ] || exit 1
