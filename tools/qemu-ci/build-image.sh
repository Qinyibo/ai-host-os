#!/usr/bin/env bash
# 构建 L0 测试镜像并落成可 UEFI 引导的磁盘镜像。
#
# 流水线：
#   1a) debootstrap 出 minbase rootfs（联网一次，缓存）
#   1b) chroot 内装内核 / 模块 / systemd-boot / zram 配置（缓存，PROVISION_VER 触发重建）
#   2)  podman build 用 os-image/Containerfile 叠出 OCI 镜像（留作以后 bootc 迁移入口）
#   3)  podman export 出 rootfs，写入 GPT 磁盘：p1=ESP(FAT32) + p2=root(ext4)
#   4)  装 systemd-boot + loader entry，产物 $DISK_IMG
#
# 用法: bash build-image.sh [--force-base]
#   FORCE_BASE 或 --force-base  强制重建成品 rootfs（改了内核/配置后用）
#   FIRMWARE=1                  额外装 linux-firmware（真机镜像用；CI 不装，省 475MB）
set -euo pipefail
source "$(dirname "$0")/lib.sh"

FORCE_BASE=0
[ "${1:-}" = "--force-base" ] && FORCE_BASE=1

ensure_dirs
need debootstrap
need podman
need sgdisk
need mkfs.ext4
need mkfs.vfat
need losetup
need tar

CHROOT="$WORK/build/chroot-$SUITE"
CTX="$WORK/build/ctx"
EXPORT_TAR="$WORK/build/rootfs-export.tar"

# 两级缓存：
#   $BASE_TAR   debootstrap 出来的纯 minbase（联网一次）
#   $PROV_TAR   装好内核 / systemd-boot / zram 配置后的成品 rootfs
PROVISION_VER="${PROVISION_VER:-3}"
BASE_TAR="$CACHE/rootfs-${SUITE}-minbase.tar"
PROV_TAR="$CACHE/rootfs-${SUITE}-provisioned-v${PROVISION_VER}.tar"

cleanup_chroot_mounts() {
  local m
  for m in sys proc dev/pts dev; do
    if mountpoint -q "$CHROOT/$m" 2>/dev/null; then
      umount -l "$CHROOT/$m" 2>/dev/null || true
    fi
  done
}

wipe_chroot() {
  cleanup_chroot_mounts
  if [ -d "$CHROOT" ]; then
    find "$CHROOT" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
  fi
  mkdir -p "$CHROOT"
}

# ---------- 1a) debootstrap minbase ----------
if [ -s "$BASE_TAR" ]; then
  log "复用 minbase rootfs: $BASE_TAR ($(du -h "$BASE_TAR" | cut -f1))"
else
  log "debootstrap $SUITE (minbase) → $CHROOT"
  wipe_chroot
  debootstrap --variant=minbase --arch=amd64 --components=main,universe \
    "$SUITE" "$CHROOT" "$MIRROR" \
    >"$LOGS/debootstrap.log" 2>&1 || { tail -30 "$LOGS/debootstrap.log" >&2; die "debootstrap 失败，见 $LOGS/debootstrap.log"; }
  log "打包 minbase → $BASE_TAR"
  rm -f "$BASE_TAR"
  tar -C "$CHROOT" -cpf "$BASE_TAR" --numeric-owner --xattrs --xattrs-include='*' .
fi

# ---------- 1b) 内核 + initramfs + 系统配置 ----------
if [ -s "$PROV_TAR" ] && [ "$FORCE_BASE" != "1" ]; then
  log "复用成品 rootfs: $PROV_TAR ($(du -h "$PROV_TAR" | cut -f1))"
else
  log "解包 minbase 并安装内核/模块 → $CHROOT"
  wipe_chroot
  tar -xpf "$BASE_TAR" -C "$CHROOT" --numeric-owner --xattrs --xattrs-include='*'

  cp /etc/resolv.conf "$CHROOT/etc/resolv.conf"
  # debootstrap 写的是官方源；chroot 里换成 MIRROR（本机实测华为云 ~44MB/s）
  if [ -f "$CHROOT/etc/apt/sources.list" ]; then
    sed -i -E "s#https?://[a-z.]*archive\.ubuntu\.com/ubuntu#${MIRROR}#g; s#https?://security\.ubuntu\.com/ubuntu#${MIRROR}#g" \
      "$CHROOT/etc/apt/sources.list"
  fi
  mount --bind /dev "$CHROOT/dev"
  mount --bind /dev/pts "$CHROOT/dev/pts"
  mount -t proc proc "$CHROOT/proc"
  mount -t sysfs sys "$CHROOT/sys"

  # 不装 linux-image-generic 元包：它会拉 linux-firmware（475MB），本机镜像源下载极慢。
  # CI 镜像只要内核 + 模块；真机镜像再开 FIRMWARE=1。
  WITH_FIRMWARE="${FIRMWARE:-0}"
  set +e
  FIRMWARE_FLAG="$WITH_FIRMWARE" chroot "$CHROOT" /bin/bash -euo pipefail -c '
    export DEBIAN_FRONTEND=noninteractive
    apt-get update >>/tmp/chroot-apt.log 2>&1 || true
    KPKG=$(apt-cache depends linux-image-generic | awk "/Depends: linux-image-[0-9]/{print \$2; exit}")
    MODPKG=${KPKG/linux-image-/linux-modules-}
    EXTRAPKG=${MODPKG/linux-modules-/linux-modules-extra-}
    echo "kernel packages: $KPKG $MODPKG $EXTRAPKG" >>/tmp/chroot-apt.log
    apt-get install -y --no-install-recommends \
      "$KPKG" "$MODPKG" "$EXTRAPKG" \
      systemd-boot-efi initramfs-tools systemd-zram-generator \
      systemd-sysv udev dbus kmod iproute2 procps ca-certificates tzdata netbase \
      nodejs \
      >>/tmp/chroot-apt.log 2>&1 || { tail -20 /tmp/chroot-apt.log; exit 1; }
    if [ "${FIRMWARE_FLAG:-0}" = "1" ]; then
      apt-get install -y --no-install-recommends linux-firmware >>/tmp/chroot-apt.log 2>&1 || exit 1
    fi
    printf "[zram0]\nzram-size = ram\ncompression-algorithm = zstd\nswap-priority = 100\n" > /etc/systemd/zram-generator.conf
    rm -f /etc/apt/apt.conf.d/20auto-upgrades /etc/apt/apt.conf.d/50unattended-upgrades
    apt-get clean
    rm -f /var/cache/apt/archives/*.deb
    mkdir -p /var/lib/ai-host/ci /var/lib/ai-host/secrets /ai
    ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
    hostnamectl --root=/ set-hostname ai-host-ci 2>/dev/null || echo ai-host-ci > /etc/hostname
    update-initramfs -u -k all
  '
  RC=$?
  set -e
  cleanup_chroot_mounts
  [ "$RC" = "0" ] || die "chroot 收尾失败 (rc=$RC)"

  log "打包成品 rootfs → $PROV_TAR"
  rm -f "$PROV_TAR"
  tar -C "$CHROOT" -cpf "$PROV_TAR" --numeric-owner --xattrs --xattrs-include='*' .
fi

BASE_TAR="$PROV_TAR"

# ---------- 2) podman build（Containerfile） ----------
log "组装构建上下文 → $CTX"
# 只清理我们自己的构建上下文目录（$WORK/build/ctx），不碰任何用户数据
case "$CTX" in
  "$WORK/build/ctx") find "$CTX" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true ;;
  *) die "拒绝清理非构建目录: $CTX" ;;
esac
mkdir -p "$CTX"
rm -f "$CTX/rootfs-base.tar"
ln "$BASE_TAR" "$CTX/rootfs-base.tar"
cp "$REPO/os-image/Containerfile" "$CTX/Containerfile"
cp -r "$REPO/os-image/sysctl.d" "$CTX/sysctl.d"
cp -r "$REPO/os-image/systemd" "$CTX/systemd"
cp -r "$QCI/guest" "$CTX/guest"
cp -r "$REPO/services/dsh-plugins/plugin-fuse-os" "$CTX/plugin-fuse-os"
cp -r "$REPO/services/dsh-plugins/dsh-daemon" "$CTX/dsh-daemon"
cp -r "$REPO/services/dsh-plugins/mock-provider" "$CTX/mock-provider"

# Node 24 + @deepseek-ai/dsh：由 tools/qemu-ci/prepare-dsh.sh 预置在 artifacts 里
for d in node dsh; do
  if [ -d "$WORK/artifacts/$d" ]; then
    log "打包 $d 到镜像上下文（$(du -sh "$WORK/artifacts/$d" | cut -f1)）"
    cp -a "$WORK/artifacts/$d" "$CTX/$d"
  else
    log "警告：缺少 $WORK/artifacts/$d，镜像里不会有 dsh"
    mkdir -p "$CTX/$d"
  fi
done

# ai-fused 二进制：cargo build 的产物（没有就打个空 tar，镜像照样能构建）
AI_FUSED_BIN="${AI_FUSED_BIN:-$WORK/artifacts/rust-target/release/ai-fused}"
STAGE="$WORK/artifacts/stage"
rm -f "$CTX/artifacts.tar"
mkdir -p "$STAGE"
find "$STAGE" -mindepth 1 -maxdepth 1 -exec rm -f {} + 2>/dev/null || true
if [ -x "$AI_FUSED_BIN" ]; then
  install -m 0755 "$AI_FUSED_BIN" "$STAGE/ai-fused"
  log "打包 ai-fused: $AI_FUSED_BIN ($(du -h "$AI_FUSED_BIN" | cut -f1))"
else
  log "警告：没有 ai-fused 二进制（$AI_FUSED_BIN），镜像里 /ai 将不可用"
fi
tar -C "$STAGE" -cf "$CTX/artifacts.tar" .

log "podman build -t $IMAGE_TAG"
# 每次构建都会留一层，老镜像清掉，避免 /var/lib/containers 无限涨
podman image prune -f >/dev/null 2>&1 || true
# chroot 隔离下不允许指定 --network，RUN 里也不需要网络
podman build --isolation=chroot --pull=never -t "$IMAGE_TAG" "$CTX" \
  >"$LOGS/podman-build.log" 2>&1 || { tail -30 "$LOGS/podman-build.log" >&2; die "podman build 失败，见 $LOGS/podman-build.log"; }
podman images --format '{{.Repository}}:{{.Tag}} {{.Size}} {{.ID}}' | grep -F "$IMAGE_TAG" || true

# ---------- 3) export rootfs ----------
log "podman export → $EXPORT_TAR"
podman rm -f ai-host-os-ci-tmp >/dev/null 2>&1 || true
podman create --name ai-host-os-ci-tmp "$IMAGE_TAG" /bin/true >/dev/null
rm -f "$EXPORT_TAR"
podman export ai-host-os-ci-tmp >"$EXPORT_TAR"
podman rm -f ai-host-os-ci-tmp >/dev/null

# ---------- 4) 磁盘镜像 ----------
log "生成 GPT 磁盘 $DISK_IMG ($DISK_SIZE)"
mkdir -p "$IMAGES"
rm -f "$DISK_IMG"
truncate -s "$DISK_SIZE" "$DISK_IMG"
sgdisk --zap-all "$DISK_IMG" >/dev/null
sgdisk -n "1:1M:+${ESP_SIZE_MB}M" -t 1:ef00 -c 1:AIHOSTESP "$DISK_IMG" >/dev/null
sgdisk -n "2:0:0" -t 2:8300 -c 2:AIHOSTROOT "$DISK_IMG" >/dev/null

LOOP="$(losetup -f --show -P "$DISK_IMG")"
log "loop=$LOOP"
cleanup_loop() {
  set +e
  umount "$WORK/build/mnt-esp" 2>/dev/null
  umount "$WORK/build/mnt-root" 2>/dev/null
  losetup -d "$LOOP" 2>/dev/null
}
trap cleanup_loop EXIT

for _ in $(seq 1 20); do [ -b "${LOOP}p1" ] && [ -b "${LOOP}p2" ] && break; sleep 0.3; done
[ -b "${LOOP}p1" ] || die "分区节点未出现: ${LOOP}p1"

mkfs.vfat -F32 -n AIHOSTESP "${LOOP}p1" >/dev/null
mkfs.ext4 -q -F -L AIHOSTROOT "${LOOP}p2"

MR="$WORK/build/mnt-root"; ME="$WORK/build/mnt-esp"
mkdir -p "$MR" "$ME"
mount "${LOOP}p2" "$MR"
mount "${LOOP}p1" "$ME"

log "解压 rootfs 到根分区"
tar -xpf "$EXPORT_TAR" -C "$MR"

# 内核与 initrd（取最高版本）
KVER="$(ls -1 "$MR"/boot/vmlinuz-* 2>/dev/null | sed 's#.*/vmlinuz-##' | sort -V | tail -1)"
[ -n "$KVER" ] || die "镜像里没有内核（/boot/vmlinuz-*）"
log "kernel=$KVER"
cp "$MR/boot/vmlinuz-$KVER" "$ME/vmlinuz"
[ -f "$MR/boot/initrd.img-$KVER" ] || die "缺少 initrd: /boot/initrd.img-$KVER"
cp "$MR/boot/initrd.img-$KVER" "$ME/initrd.img"

SB="$(find "$MR/usr/lib/systemd/boot/efi" -name 'systemd-bootx64.efi' 2>/dev/null | head -1)"
[ -n "$SB" ] || die "缺少 systemd-bootx64.efi（systemd-boot-efi 未装？）"
mkdir -p "$ME/EFI/BOOT" "$ME/loader/entries"
cp "$SB" "$ME/EFI/BOOT/BOOTX64.EFI"

cat >"$ME/loader/loader.conf" <<EOF
default ai-host-ci
timeout 0
console-mode max
EOF

cat >"$ME/loader/entries/ai-host-ci.conf" <<EOF
title   AI Host OS CI ($SUITE)
linux   /vmlinuz
initrd  /initrd.img
options root=/dev/vda2 rw console=tty0 console=ttyS0,115200 systemd.show_status=1 loglevel=4
EOF

# ---- 回滚演练用的 A/B 引导项（ROLLBACK_DRILL=1）----
# 用 systemd-boot 的 boot counting：文件名前缀 "+<tries-left>-<tries-done>-"。
# B 槽故意指向不存在的 root 设备，模拟"坏更新"：连续 3 次启动失败后，loader 会跳过它回落 A。
if [ "${ROLLBACK_DRILL:-0}" = "1" ]; then
  cp "$ME/loader/entries/ai-host-ci.conf" "$ME/loader/entries/+3-0-slot-a.conf"
  sed -i 's/root=\/dev\/vda2/root=\/dev\/vda9/' "$ME/loader/entries/+3-0-slot-a.conf"
  mv "$ME/loader/entries/+3-0-slot-a.conf" "$ME/loader/entries/+3-0-slot-b.conf"
  sed -i 's/^title.*/title   AI Host OS CI BROKEN SLOT (rollback drill)/' "$ME/loader/entries/+3-0-slot-b.conf"
  # good 槽也带上计数前缀，确保 fallback 目标是合法 boot-counting 条目
  cp "$ME/loader/entries/ai-host-ci.conf" "$ME/loader/entries/+3-0-slot-a.conf"
  sed -i 's/^title.*/title   AI Host OS CI GOOD SLOT (A)/' "$ME/loader/entries/+3-0-slot-a.conf"
  cat >"$ME/loader/loader.conf" <<EOF
default +3-0-slot-b.conf
timeout 1
console-mode max
EOF
  log "回滚演练布局：B 槽 root=/dev/vda9（故意坏），A 槽正常，默认先试 B"
fi

cat >"$MR/etc/fstab" <<EOF
LABEL=AIHOSTROOT  /          ext4  defaults,noatime        0 1
LABEL=AIHOSTESP   /boot/efi  vfat  umask=0077              0 1
EOF

log "卸载并收尾"
umount "$ME"; umount "$MR"
losetup -d "$LOOP"
trap - EXIT

sync
log "镜像构建完成: $DISK_IMG ($(du -h --apparent-size "$DISK_IMG" | cut -f1) 表观, $(du -h "$DISK_IMG" | cut -f1) 实占)"
echo "$DISK_IMG"
