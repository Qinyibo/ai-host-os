#!/usr/bin/env bash
# QEMU-CI 总入口：契约校验 → 构建镜像 → 4GB QEMU 启动 → 抓指标/日志/截屏 → 出报告。
#
# 用法:
#   bash ci.sh                 # 完整跑一次
#   bash ci.sh --skip-build    # 复用已有镜像
#   bash ci.sh --mem 8192      # 换内存
set -euo pipefail
source "$(dirname "$0")/lib.sh"

SKIP_BUILD=0
MEM_MB=4096
while [ $# -gt 0 ]; do
  case "$1" in
    --skip-build) SKIP_BUILD=1 ;;
    --mem) MEM_MB="$2"; shift ;;
    *) die "未知参数: $1" ;;
  esac
  shift
done

ensure_dirs
RUN_ID="${RUN_ID:-$(new_run_id)}"
OUTDIR="$OUT_DIR/$RUN_ID"
mkdir -p "$OUTDIR"

log "==== QEMU-CI run $RUN_ID (mem=${MEM_MB}MB) ===="

# 1) 契约
log "[1/4] 校验 /ai/* 契约"
python3 "$REPO/schemas/validate.py" --selftest >"$OUTDIR/contracts.txt" 2>&1 || {
  cat "$OUTDIR/contracts.txt" >&2; die "契约校验失败"; }
tail -1 "$OUTDIR/contracts.txt"

# 2) 镜像
if [ "$SKIP_BUILD" = "1" ]; then
  log "[2/4] 跳过镜像构建（--skip-build）"
  [ -f "$DISK_IMG" ] || die "没有可用镜像: $DISK_IMG"
else
  log "[2/4] 构建镜像"
  bash "$QCI/build-image.sh" >"$OUTDIR/build.txt" 2>&1 || { tail -30 "$OUTDIR/build.txt" >&2; die "镜像构建失败"; }
  tail -1 "$OUTDIR/build.txt"
fi

# 3) 启动 + 采集
log "[3/4] QEMU 启动与采集"
set +e
bash "$QCI/run-qemu.sh" "$OUTDIR" "$MEM_MB"
BOOT_RC=$?
set -e
[ "$BOOT_RC" = "0" ] || log "启动/采集返回 $BOOT_RC（继续尝试解析已有日志）"

# 4) 解析
log "[4/4] 解析指标"
python3 "$QCI/parse-report.py" "$OUTDIR" | tee "$OUTDIR/parse.json"

log "产物目录: $OUTDIR"
if [ -f "$OUTDIR/summary.md" ]; then
  echo
  cat "$OUTDIR/summary.md"
fi
[ "$BOOT_RC" = "0" ] || exit "$BOOT_RC"
