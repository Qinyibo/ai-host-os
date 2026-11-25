#!/bin/bash
# ai-data-init.sh —— 数据卷初始化与挂载（D 阶段：btrfs 只做数据盘，root 保持 ext4）
#
# 布局（全部来自独立数据盘，QEMU 里是 /dev/vdb，真机是第二块盘/分区）：
#   @state     -> /var/lib/ai-host        （索引/审计/浏览器状态/快照）
#   @work      -> /var/lib/ai-host/work   （FUSE /work 的 backend；/work 本身是 FUSE 挂载点）
#   @artifacts -> /artifacts              （内容寻址 CAS）
#
# 挂载参数固定 noatime,compress=zstd:1,space_cache=v2；qgroup 上限 @work 2G、@artifacts 4G。
# 没有数据盘时**不阻塞开机**（老机器/单盘场景仍然能起，只是没有 btrfs 能力）。
set -uo pipefail

DEV="${AI_DATA_DEV:-/dev/vdb}"
OPTS="noatime,compress=zstd:1,space_cache=v2"
STATE=/var/lib/ai-host
WORK=$STATE/work
ART=/artifacts
TMP=/mnt/ai-data
DATA_LABEL=AIHOSTDATA

log() { echo "ai-data: $*"; }

# host → guest 控制盘（run-qemu.sh 挂的 4KB 只读小盘）：
#   AI_DATA_QGROUP=0 关闭 qgroup（A/B 实验用），默认 1 = 现状
AI_DATA_QGROUP="${AI_DATA_QGROUP:-}"
for _b in /sys/block/vd*; do
  [ -e "$_b/size" ] || continue
  _sz=$(cat "$_b/size" 2>/dev/null || echo 0)
  if [ "${_sz:-0}" -gt 0 ] && [ "${_sz:-0}" -le 64 ]; then
    _ctl=$(dd if="/dev/$(basename "$_b")" bs=512 count=1 2>/dev/null | tr -d '\000' | head -c 256)
    case "$_ctl" in *AI_DATA_QGROUP=0*) [ -n "$AI_DATA_QGROUP" ] || AI_DATA_QGROUP=0 ;; esac
    break
  fi
done
[ -n "${AI_DATA_QGROUP:-}" ] || AI_DATA_QGROUP=1
log "qgroup 模式：AI_DATA_QGROUP=$AI_DATA_QGROUP"

[ -b "$DEV" ] || { log "没有数据盘 $DEV，跳过（root 保持 ext4 单盘模式）"; exit 0; }
# 有数据盘却没有 btrfs 能力 = 配置错误，必须 fail loud（不能静默降级成"没测 btrfs 的绿"）
command -v mkfs.btrfs >/dev/null 2>&1 || { log "FATAL: 有数据盘 $DEV 但镜像里没有 btrfs-progs"; exit 1; }
modprobe btrfs 2>/dev/null || true
if ! grep -qw btrfs /proc/filesystems; then
  log "FATAL: 内核不支持 btrfs（/proc/filesystems 里没有），数据盘无法挂载"
  exit 1
fi

# 已有挂载就别重复挂（重复调用是幂等的）
if mountpoint -q "$STATE" 2>/dev/null && mount -t btrfs | grep -q " on $STATE "; then
  log "数据卷已挂载，跳过"
  exit 0
fi

if ! blkid -p -o value -s TYPE "$DEV" 2>/dev/null | grep -q btrfs; then
  log "首次使用，格式化 $DEV（btrfs）"
  # 单盘上 DUP 不是冗余（同一物理盘写两份，盘坏一起丢），实测 20k 小文件省 50.4% 元数据空间；
  # 将来上多盘 RAID1 时改回 DUP/RAID1（见 docs/RFC-DEVIATIONS.md D16）。
  mkfs.btrfs -f -m single -d single -L "$DATA_LABEL" "$DEV" >/dev/null || { log "mkfs.btrfs 失败"; exit 1; }
fi

mkdir -p "$TMP"
mount -o "$OPTS" "$DEV" "$TMP" || { log "顶层挂载失败"; exit 1; }

# 子卷（幂等）
for sv in @state @work @artifacts; do
  if [ ! -d "$TMP/$sv" ]; then
    btrfs subvolume create "$TMP/$sv" >/dev/null || { log "创建子卷 $sv 失败"; umount "$TMP"; exit 1; }
    log "创建子卷 $sv"
  fi
done

# 首次挂载时把根分区上的既有状态搬进子卷（保住索引/审计/浏览器状态）
seed() { # $1=source dir  $2=dest subvol dir
  local src="$1" dst="$2"
  [ -d "$src" ] || return 0
  if [ -z "$(ls -A "$dst" 2>/dev/null)" ] && [ -n "$(ls -A "$src" 2>/dev/null)" ]; then
    log "迁移既有内容 $src -> $dst"
    cp -a "$src/." "$dst/" 2>/dev/null || true
  fi
}
seed "$STATE" "$TMP/@state"
seed "$WORK" "$TMP/@work"
seed "$ART" "$TMP/@artifacts"

umount "$TMP" || { log "顶层卸载失败"; exit 1; }

mkdir -p "$STATE" "$WORK" "$ART"
mount -o "$OPTS,subvol=@state" "$DEV" "$STATE" || { log "@state 挂载失败"; exit 1; }
mount -o "$OPTS,subvol=@work" "$DEV" "$WORK" || { log "@work 挂载失败"; exit 1; }
mount -o "$OPTS,subvol=@artifacts" "$DEV" "$ART" || { log "@artifacts 挂载失败"; exit 1; }

# qgroup：先开配额统计，再设上限（失败只告警，不阻塞开机）
# AI_DATA_QGROUP=0 时完全不开——FUSE 层已有 200MB/2000 inode 硬配额，容量控制不靠它。
if [ "$AI_DATA_QGROUP" = "1" ]; then
  btrfs quota enable "$STATE" >/dev/null 2>&1 || true
  btrfs qgroup limit 2G "$WORK" >/dev/null 2>&1 || log "qgroup @work 2G 设置失败（继续）"
  btrfs qgroup limit 4G "$ART" >/dev/null 2>&1 || log "qgroup @artifacts 4G 设置失败（继续）"
else
  log "qgroup 已关闭（AI_DATA_QGROUP=0）"
fi
echo "$AI_DATA_QGROUP" > "$STATE/.qgroup_mode" 2>/dev/null || true

mkdir -p "$WORK" "$STATE/index/spool" "$STATE/snapshots" "$ART"
log "就绪：$(mount | grep -c " on $STATE\| on $WORK\| on $ART ") 个挂载点"
mount | grep " on $STATE \| on $WORK \| on $ART " | sed 's/^/ai-data:   /'
exit 0
