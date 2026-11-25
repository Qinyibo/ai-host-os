#!/usr/bin/env bash
# write-usb.sh —— 把镜像写到 U 盘（真机准备；本脚本不自动执行）
#
# 用法:
#   bash write-usb.sh /dev/sdX [--force]
#
# 安全约束（无人值守，但绝不误擦硬盘）：
#   - 目标必须是可移动块设备（lsblk RM=1），否则必须显式 --force
#   - 目标不能是系统盘/挂载中的盘；写前二次确认容量 ≥ 镜像大小
#   - 只用 dd + sync，不分区、不 mkfs（镜像是整盘 GPT）
set -uo pipefail
source "$(dirname "$0")/lib.sh"

DEV="${1:-}"
FORCE=0
[ "${2:-}" = "--force" ] && FORCE=1
[ -n "$DEV" ] || die "用法: write-usb.sh /dev/sdX [--force]"
[ -b "$DEV" ] || die "$DEV 不是块设备"
IMG="${IMG:-$IMAGES/ai-host-os-demo.img}"
[ -f "$IMG" ] || die "镜像不存在: $IMG（先跑 build-image.sh --demo）"

need lsblk
need dd

# 1) 可移动性 + 系统盘检查
RM=$(lsblk -ndo RM "$DEV" 2>/dev/null | tr -d ' ')
[ "$RM" = "1" ] || { [ "$FORCE" = "1" ] || die "$DEV 不是可移动设备（RM=$RM）；确认后加 --force"; }
ROOT_SRC=$(findmnt -no SOURCE / 2>/dev/null || true)
case "$ROOT_SRC" in
  "$DEV"*) die "$DEV 承载根文件系统，拒绝写入" ;;
esac
if lsblk -no MOUNTPOINT "$DEV" 2>/dev/null | grep -qv '^$'; then
  die "$DEV 上有挂载点，先卸载"
fi

# 2) 容量检查
IMG_SIZE=$(stat -c %s "$IMG")
DEV_SIZE=$(blockdev --getsize64 "$DEV")
[ "$DEV_SIZE" -ge "$IMG_SIZE" ] || die "U 盘太小：$DEV_SIZE < $IMG_SIZE"

log "目标: $DEV ($(numfmt --to=iec "$DEV_SIZE"))  镜像: $IMG ($(numfmt --to=iec "$IMG_SIZE"))"
log "开始写入（dd bs=4M conv=fsync）…"
dd if="$IMG" of="$DEV" bs=4M conv=fsync status=progress
sync
log "写入完成。拔盘前请再执行一次 sync；真机启动需 UEFI 模式（见 docs/specs/HARDWARE.md）"
