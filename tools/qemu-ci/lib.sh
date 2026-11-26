#!/usr/bin/env bash
# 公共函数库：路径、日志、run-id。
# 只允许写 $WORK(/srv/ai-host-os) 与 $REPO(/mnt/d/AI-Host-OS)。
set -uo pipefail

export REPO="${REPO:-/mnt/d/AI-Host-OS}"
export WORK="${WORK:-/srv/ai-host-os}"
export CACHE="$WORK/cache"
export IMAGES="$WORK/images"
export LOGS="$WORK/logs"
export OUT_DIR="$REPO/out"
export QCI="$REPO/tools/qemu-ci"

# 基础镜像参数（换发行版时改这里）
export SUITE="${SUITE:-noble}"
# 实测：archive.ubuntu.com ≈ 43 KB/s（不可用）；华为云 44 MB/s、阿里云 22 MB/s、USTC 8 MB/s。
# 用 http：minbase rootfs 里没有 ca-certificates，https 会在 chroot 阶段证书校验失败。
export MIRROR="${MIRROR:-http://mirrors.huaweicloud.com/ubuntu}"
export IMAGE_TAG="${IMAGE_TAG:-ai-host-os:ci}"
export DISK_IMG="${DISK_IMG:-$IMAGES/ai-host-os-ci.img}"
# 根盘 8GB：装完基础应用后 6GB 盘只剩 ~1.6GB 空闲（pcmanfm 截图实测 1.6GiB/5.3GiB），
# 而 ArtCraft 一个应用 18–68MB，轻度办公装几个就满了。最低磁盘 8GB（见 docs/specs/HARDWARE.md）。
export DISK_SIZE="${DISK_SIZE:-8G}"
export ESP_SIZE_MB="${ESP_SIZE_MB:-512}"
export BASE_TAR="${BASE_TAR:-$CACHE/rootfs-${SUITE}-base.tar}"

log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()  { log "FATAL: $*"; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "缺少命令: $1（先跑 install-deps.sh）"; }

ensure_dirs() {
  mkdir -p "$CACHE" "$IMAGES" "$LOGS" "$OUT_DIR"
}

new_run_id() {
  date +%Y%m%dT%H%M%S
}
