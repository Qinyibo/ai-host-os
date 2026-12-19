#!/usr/bin/env bash
# 在 ai-host-build (Ubuntu 24.04) 内安装 qemu-ci 构建依赖。
# 只写 $LOG 与 apt 系统目录；不接触宿主 Windows 侧。
set -euo pipefail

LOG="${LOG:-/srv/ai-host-os/logs/apt-install.log}"
mkdir -p "$(dirname "$LOG")"

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_SUSPEND=1

exec >>"$LOG" 2>&1

echo "=== install-deps start $(date -Is) ==="
apt-get update
apt-get install -y --no-install-recommends \
  build-essential make git jq curl ca-certificates \
  qemu-system-x86 qemu-utils \
  ovmf \
  podman uidmap slirp4netns containers-storage crun \
  debootstrap \
  python3-jsonschema python3-jinja2 \
  python3-pip python3-pil \
  file xz-utils zstd cpio \
  dosfstools e2fsprogs uuid-runtime \
  grub-common grub-efi-amd64-bin \
  netcat-openbsd iproute2 procps \
  less vim-tiny
echo "=== install-deps done $(date -Is) ==="
echo "EXIT=0"
