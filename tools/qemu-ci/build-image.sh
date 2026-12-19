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
# 用法: bash build-image.sh [--demo|demo] [--hot|hot] [--ci|ci] [--force-base]
#   --demo / demo              构建带真桌面的 demo 镜像（默认 demo 槽位）
#   --hot  / hot               构建热注入用的 hot 镜像（隐含 demo）
#   --ci   / ci                构建无头 CI 镜像
#   FORCE_BASE 或 --force-base  强制重建成品 rootfs（改了内核/配置后用）
#   FIRMWARE=1                  额外装 linux-firmware（真机镜像用；CI 不装，省 475MB）
set -euo pipefail
source "$(dirname "$0")/lib.sh"

FORCE_BASE=0
DEMO="${DEMO:-0}"
HOT="${HOT:-0}"
for arg in "$@"; do
  case "$arg" in
    --force-base) FORCE_BASE=1 ;;
    --demo|demo) DEMO=1 ;;
    --hot|hot) HOT=1; DEMO=1 ;;
    --ci|ci) DEMO=0; HOT=0 ;;
    *)
      # 不认识的参数直接报错退出：以前会静默忽略，`build-image.sh demo` 会悄悄建出 CI 镜像
      echo "build-image.sh: 不认识的参数 '$arg'（可用：--demo|demo / --hot|hot / --ci|ci / --force-base）" >&2
      exit 2
      ;;
  esac
done

ensure_dirs
# demo / 回滚演练 / 热注入都落成单独文件，绝不覆盖 CI 用的镜像
# 注意顺序：HOT 优先（HOT 隐含 DEMO）
if [ "$HOT" = "1" ] && [ "${DISK_IMG##*/}" = "ai-host-os-ci.img" ]; then
  DISK_IMG="$IMAGES/ai-host-os-hot.img"
elif [ "$DEMO" = "1" ] && [ "${DISK_IMG##*/}" = "ai-host-os-ci.img" ]; then
  DISK_IMG="$IMAGES/ai-host-os-demo.img"
fi
if [ -n "${ROLLBACK_DRILL:-}" ] && [ "${DISK_IMG##*/}" = "ai-host-os-ci.img" ]; then
  DISK_IMG="$IMAGES/ai-host-os-drill.img"
fi

AI_FUSED_BIN="${AI_FUSED_BIN:-$WORK/artifacts/rust-target/release/ai-fused}"
PROVISION_VER="${PROVISION_VER:-14}"

# ---- 内容哈希缓存：输入没变就直接复用镜像，不重跑 debootstrap/podman ----
image_inputs_hash() {
  {
    sha256sum "$REPO/os-image/Containerfile" 2>/dev/null
    find "$REPO/os-image" -type f -printf '%P %s %T@\n' 2>/dev/null | sort
    find "$REPO/services" -type f -printf '%P %s %T@\n' 2>/dev/null | sort
    find "$REPO/crates/ai-fused" -type f -printf '%P %s %T@\n' 2>/dev/null | sort
    find "$QCI/guest" -type f -printf '%P %s %T@\n' 2>/dev/null | sort
    sha256sum "$QCI/build-image.sh" 2>/dev/null
    echo "FLAGS provision=$PROVISION_VER demo=$DEMO hot=$HOT rollback=${ROLLBACK_DRILL:-none} suite=$SUITE"
    sha256sum "$AI_FUSED_BIN" 2>/dev/null || echo "no-ai-fused-bin"
    du -sb "$WORK/artifacts/node" "$WORK/artifacts/dsh" 2>/dev/null
  } | sha256sum | cut -d' ' -f1
}

HASH_FILE="$IMAGES/.$(basename "$DISK_IMG").sha256"
CUR_HASH="$(image_inputs_hash)"
if [ -f "$DISK_IMG" ] && [ -f "$HASH_FILE" ] && [ "$(cat "$HASH_FILE")" = "$CUR_HASH" ] && [ "$FORCE_BASE" != "1" ]; then
  log "镜像缓存命中（$CUR_HASH），复用 $DISK_IMG，跳过 debootstrap/podman"
  echo "$DISK_IMG"
  exit 0
fi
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
PROVISION_VER="${PROVISION_VER:-14}"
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

  # 上游 deb / 静态二进制：GitHub release 直连在本机被断流（16:24 实测 0 字节 + curl 56），
  # 走 gh-proxy 镜像；已有缓存就不重复下载（sha 记在 apps/SHA256SUMS）。
  APPS_CACHE="${APPS_CACHE:-$CACHE/apps}"
  mkdir -p "$APPS_CACHE"
  # GitHub release 直连在本机被断流；镜像代理也不稳定（2026-12-20 实测 gh-proxy.com SSL 断、
  # ghproxy.net 可用但很慢、v6.gh-proxy.com 最快）。按顺序尝试多个前缀，全部失败才放弃；
  # 可用 GH_PROXY 显式指定单个前缀。--http1.1：部分代理对 HTTP/2 会 INTERNAL_ERROR。
  GH_PROXY="${GH_PROXY:-}"
  GH_PROXIES=()
  if [ -n "$GH_PROXY" ]; then
    GH_PROXIES=("$GH_PROXY")
  else
    GH_PROXIES=("https://v6.gh-proxy.com/" "https://ghproxy.net/" "https://gh-proxy.com/" "")
  fi
  fetch_asset() { # fetch_asset <url> <out>
    local url="$1" out="$2" i prefix
    [ -s "$out" ] && return 0
    for prefix in "${GH_PROXIES[@]}"; do
      for i in 1 2; do
        if curl -fSL --http1.1 -C - --retry 2 --retry-delay 2 --connect-timeout 20 --max-time 900 \
             -o "$out.part" "${prefix}${url}" && [ -s "$out.part" ]; then
          mv "$out.part" "$out"; return 0
        fi
        log "下载失败（${prefix:-direct} 第 $i 次）: $url"
      done
    done
    return 1
  }
  fetch_asset \
    "https://github.com/storytold/craft-launcher/releases/download/v0.20.3/artcraft-launcher-0.20.3-linux-x86_64.deb" \
    "$APPS_CACHE/artcraft-launcher-0.20.3-linux-x86_64.deb" || log "警告：artcraft launcher 下载失败，镜像里不会有"
  fetch_asset \
    "https://github.com/ouch-org/ouch/releases/download/0.8.3/ouch-x86_64-unknown-linux-gnu.tar.gz" \
    "$APPS_CACHE/ouch-x86_64-unknown-linux-gnu.tar.gz" || log "警告：ouch 下载失败"
  [ -s "$APPS_CACHE/artcraft-launcher-0.20.3-linux-x86_64.deb" ] && \
    cp -f "$APPS_CACHE/artcraft-launcher-0.20.3-linux-x86_64.deb" "$CHROOT/tmp/artcraft-launcher.deb"
  [ -s "$APPS_CACHE/ouch-x86_64-unknown-linux-gnu.tar.gz" ] && \
    cp -f "$APPS_CACHE/ouch-x86_64-unknown-linux-gnu.tar.gz" "$CHROOT/tmp/ouch.tar.gz"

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
      "$KPKG" "$MODPKG" \
      systemd-boot-efi initramfs-tools systemd-zram-generator \
      systemd-sysv udev dbus kmod iproute2 procps ca-certificates tzdata netbase \
      btrfs-progs \
      curl dnsutils libc-bin \
      nodejs grub-efi-amd64-bin grub-common openssh-server \
      >>/tmp/chroot-apt.log 2>&1 || { tail -20 /tmp/chroot-apt.log; exit 1; }
    # 桌面会话：sway（MIT）+ seatd + 中文输入法（LGPL，独立包）+ Xwayland
    apt-get install -y --no-install-recommends \
      sway seatd fcitx5 fcitx5-chinese-addons xwayland dbus-x11 grim jq \
      >>/tmp/chroot-apt.log 2>&1 || { tail -20 /tmp/chroot-apt.log; exit 1; }
    # Chromium（Playwright headless shell）运行库：浏览器池 spike 用
    apt-get install -y --no-install-recommends \
      libnss3 libnspr4 libatk1.0-0t64 libatk-bridge2.0-0t64 libcups2t64 libdrm2 \
      libxkbcommon0 libgbm1 libxcomposite1 libxdamage1 libxrandr2 libxfixes3 \
      libxext6 libx11-6 libxcb1 libxrender1 libxi6 libxtst6 libasound2t64 \
      libpango-1.0-0 libcairo2 libglib2.0-0t64 libdbus-1-3 libexpat1 \
      libfontconfig1 fonts-liberation \
      >>/tmp/chroot-apt.log 2>&1 || \
    apt-get install -y --no-install-recommends \
      libnss3 libnspr4 libatk1.0-0 libatk-bridge2.0-0 libcups2 libdrm2 \
      libxkbcommon0 libgbm1 libxcomposite1 libxdamage1 libxrandr2 libxfixes3 \
      libxext6 libx11-6 libxcb1 libxrender1 libxi6 libxtst6 libasound2 \
      libpango-1.0-0 libcairo2 libglib2.0-0 libdbus-1-3 libexpat1 \
      libfontconfig1 fonts-liberation \
      >>/tmp/chroot-apt.log 2>&1 || { tail -20 /tmp/chroot-apt.log; exit 1; }
    # 基础应用（2026-11-26 一轮装齐，别分多次重建）：
    #   foot 终端 / pcmanfm 文件 / mpv 视频 / imv 图片 / xarchiver 压缩 / nftables 防火墙
    #   mesa-vulkan-drivers 带 lavapipe（LLVM 软件 Vulkan）：ArtCraft 那批 wgpu 必需，
    #   否则 guest 里就是 `vkCreateInstance: Found no drivers!`；vulkan-tools 供 vulkaninfo 验收。
    apt-get install -y --no-install-recommends \
      foot pcmanfm mpv imv xarchiver nftables \
      mesa-vulkan-drivers libvulkan1 python3-qrcode \
      >>/tmp/chroot-apt.log 2>&1 || { tail -20 /tmp/chroot-apt.log; exit 1; }
    # vulkan-tools 只是验收用（vulkaninfo），不进镜像：验收脚本临时 apt 装一下就行。
    # lavapipe 之外整族 ICD 驱动全删（intel / intel_hasvk / radeon / virtio，约 42MB）：
    # QEMU 与真机都用不到，ArtCraft 的 wgpu 只需要 lavapipe(lvp)。
    for icd in /usr/share/vulkan/icd.d/*.json; do
      case "$icd" in *lvp_icd*) ;; *) rm -f "$icd" ;; esac
    done
    rm -f /usr/lib/x86_64-linux-gnu/libvulkan_intel.so \
          /usr/lib/x86_64-linux-gnu/libvulkan_intel_hasvk.so \
          /usr/lib/x86_64-linux-gnu/libvulkan_radeon.so \
          /usr/lib/x86_64-linux-gnu/libvulkan_virtio.so
    echo "vulkan ICD 精简后：$(ls /usr/share/vulkan/icd.d/ | tr "\n" " ")" >>/tmp/chroot-apt.log
    # ouch：Rust 全格式压缩 CLI（发行版没有这个包，用上游静态 musl/gnu 产物装到 /usr/local/bin）
    if [ -s /tmp/ouch.tar.gz ]; then
      rm -rf /tmp/ouch && mkdir -p /tmp/ouch
      tar -xzf /tmp/ouch.tar.gz -C /tmp/ouch
      install -m 0755 "$(find /tmp/ouch -type f -name ouch | head -1)" /usr/local/bin/ouch
      rm -rf /tmp/ouch /tmp/ouch.tar.gz
    else
      echo "WARNING: 没有 ouch 包，CLI 压缩缺失" >>/tmp/chroot-apt.log
    fi
    # ArtCraft launcher（官方 deb，只装启动器；17 个应用由用户在 launcher 里按需下载）
    if [ -s /tmp/artcraft-launcher.deb ]; then
      apt-get install -y --no-install-recommends /tmp/artcraft-launcher.deb \
        >>/tmp/chroot-apt.log 2>&1 || { echo "artcraft launcher install failed" >>/tmp/chroot-apt.log; tail -20 /tmp/chroot-apt.log; exit 1; }
      rm -f /tmp/artcraft-launcher.deb
    else
      echo "WARNING: 没有 artcraft launcher deb，跳过" >>/tmp/chroot-apt.log
    fi
    # 只从 modules-extra 里取 zram，不要那 114MB 的老机外设模块（省磁盘，也少一点内核内存）
    cd /tmp && apt-get download "$EXTRAPKG" >>/tmp/chroot-apt.log 2>&1 || echo "download extra failed, zram may be missing" >>/tmp/chroot-apt.log
    KVER=$(ls /lib/modules | sort -V | tail -1)
    if ls /tmp/linux-modules-extra-*.deb >/dev/null 2>&1; then
      dpkg-deb -x /tmp/linux-modules-extra-*.deb /tmp/extra
      mkdir -p "/lib/modules/$KVER/kernel/drivers/block/zram"
      cp -a /tmp/extra/lib/modules/"$KVER"/kernel/drivers/block/zram/* \
            "/lib/modules/$KVER/kernel/drivers/block/zram/" 2>/dev/null || true
      # 如果 zsmalloc 只在 extra 里，也一起带上
      if ! find "/lib/modules/$KVER" -name 'zsmalloc.ko*' | grep -q .; then
        find /tmp/extra -name 'zsmalloc.ko*' -exec cp -a {} "/lib/modules/$KVER/kernel/mm/" \; 2>/dev/null || true
      fi
      rm -f /tmp/linux-modules-extra-*.deb
      rm -rf /tmp/extra
    fi
    depmod -a "$KVER" || true
    if [ "${FIRMWARE_FLAG:-0}" = "1" ]; then
      apt-get install -y --no-install-recommends linux-firmware >>/tmp/chroot-apt.log 2>&1 || exit 1
    fi
    printf "[zram0]\nzram-size = ram\ncompression-algorithm = zstd\nswap-priority = 100\n" > /etc/systemd/zram-generator.conf
    rm -f /etc/apt/apt.conf.d/20auto-upgrades /etc/apt/apt.conf.d/50unattended-upgrades
    apt-get clean
    rm -f /var/cache/apt/archives/*.deb
    # apt lists 实测 111MB：apt-get update 的产物，运行时完全不需要，别打进镜像
    rm -rf /var/lib/apt/lists/*
    # 文档/手册不进镜像（Containerfile 也会裁一次，这里在 rootfs 缓存层就裁掉，省 tar 体积）
    find /usr/share/doc -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
    find /usr/share/man -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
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
cp -r "$REPO/os-image/nft" "$CTX/nft"
cp -r "$REPO/os-image/apps" "$CTX/apps"
cp "$REPO/os-image/bin/ai-firewall.sh" "$CTX/ai-firewall.sh"
cp -r "$QCI/guest" "$CTX/guest"
cp -r "$REPO/services/dsh-plugins/plugin-fuse-os" "$CTX/plugin-fuse-os"
cp -r "$REPO/services/dsh-plugins/dsh-daemon" "$CTX/dsh-daemon"
cp -r "$REPO/services/dsh-plugins/mock-provider" "$CTX/mock-provider"
cp -r "$REPO/services/browser-pool" "$CTX/browser-pool"
cp -r "$REPO/services/workspaced" "$CTX/workspaced"
cp "$REPO/os-image/bin/boot-health.sh" "$CTX/boot-health.sh"
cp "$REPO/os-image/bin/ai-data-init.sh" "$CTX/ai-data-init.sh"
cp -r "$REPO/os-image/ui" "$CTX/ui"
cp -r "$REPO/os-image/fonts" "$CTX/fonts"
cp -r "$REPO/tools/qemu-ci/browser-spike" "$CTX/browser-spike"
cp "$REPO/tools/qemu-ci/net-probe.sh" "$CTX/net-probe.sh"
cp "$REPO/tools/qemu-ci/dsh-scale-zero.sh" "$CTX/dsh-scale-zero.sh"
# Chromium headless shell（Playwright build，BSD）：浏览器池 spike 用
CHROME_SRC=/root/.cache/ms-playwright/chromium_headless_shell-1148/chrome-linux
if [ -d "$CHROME_SRC" ]; then
  log "打包 chromium headless shell（$(du -sh "$CHROME_SRC" | cut -f1)）"
  rm -rf "$CTX/chromium"
  mkdir -p "$CTX/chromium"
  cp -a "$CHROME_SRC" "$CTX/chromium/chrome-linux"
else
  log "警告：没有 chromium headless shell（$CHROME_SRC），浏览器池 spike 无法运行"
  mkdir -p "$CTX/chromium/chrome-linux"
fi

# 完整 Chromium（Playwright build）：桌面 shell kiosk 上屏用（headless_shell 不能上屏）
CHROME_FULL=/root/.cache/ms-playwright/chromium-1148/chrome-linux
if [ -d "$CHROME_FULL" ]; then
  log "打包完整 chromium（$(du -sh "$CHROME_FULL" | cut -f1)）"
  rm -rf "$CTX/chromium-full"
  mkdir -p "$CTX/chromium-full"
  cp -a "$CHROME_FULL" "$CTX/chromium-full/chrome-linux"
else
  log "警告：没有完整 chromium（$CHROME_FULL），桌面 kiosk 无法上屏"
  mkdir -p "$CTX/chromium-full/chrome-linux"
fi

# kiosk 开关：只有 demo/真机镜像写 1；CI/hot 无头镜像留空
mkdir -p "$CTX/ai-host"
if [ "$DEMO" = "1" ] && [ "$HOT" != "1" ]; then echo 1 > "$CTX/ai-host/kiosk.enabled"; else : > "$CTX/ai-host/kiosk.enabled"; fi
cp "$REPO/os-image/bin/ai-shell-kiosk.sh" "$CTX/ai-shell-kiosk.sh"
cp "$REPO/os-image/bin/ai-shell-window.sh" "$CTX/ai-shell-window.sh"
cp "$REPO/os-image/bin/ai-panel.sh" "$CTX/ai-panel.sh"
cp "$REPO/os-image/bin/ai-shot.sh" "$CTX/ai-shot.sh"
# 远程控制台 v2（AI 接入：REST + MCP）；以前只在验证脚本里热注入，镜像里其实没有
cp "$REPO/os-image/lib/ai-remote.py" "$CTX/ai-remote.py"
# 完整 Chromium 的额外运行库（headless_shell 用不到，基础 rootfs 没装）
mkdir -p "$CTX/kiosk-libs"
for lib in /usr/lib/x86_64-linux-gnu/libgtk-3.so.0* /usr/lib/x86_64-linux-gnu/libvulkan.so.1*; do
  [ -e "$lib" ] && cp -a "$lib" "$CTX/kiosk-libs/" || true
done
log "随附 kiosk 库：$(ls "$CTX/kiosk-libs" 2>/dev/null | tr '\n' ' ')"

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
# 真桌面背景层（wlr-layer-shell background：壁纸 + 桌面图标，纯 CPU 绘制）
AI_DESKTOP_BIN="${AI_DESKTOP_BIN:-$WORK/artifacts/rust-target/release/ai-desktop}"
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
# 真桌面背景层（wlr-layer-shell background：壁纸 + 桌面图标）
if [ -x "${AI_DESKTOP_BIN:-}" ]; then
  install -m 0755 "$AI_DESKTOP_BIN" "$STAGE/ai-desktop"
  log "打包 ai-desktop: $AI_DESKTOP_BIN ($(du -h "$AI_DESKTOP_BIN" | cut -f1))"
else
  log "警告：没有 ai-desktop 二进制（${AI_DESKTOP_BIN:-}），桌面会只有纯色背景"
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

# ---- DEMO 变体：给用户一个能亲手敲命令的镜像 ----
if [ "$DEMO" = "1" ]; then
  log "DEMO 变体：启用 tty1 getty + root 免密自动登录 + 演示横幅"
  # 0) 时区：镜像默认是 UTC，桌面时钟会差 8 小时（回归过一次），demo 直接落本地时区
  rm -f "$MR/etc/localtime"
  cp -f "$MR/usr/share/zoneinfo/Asia/Shanghai" "$MR/etc/localtime" 2>/dev/null || true
  echo "Asia/Shanghai" >"$MR/etc/timezone"
  # 1) 撤掉 CI 镜像里对 tty1 的屏蔽
  rm -f "$MR/etc/systemd/system/getty@tty1.service"
  mkdir -p "$MR/etc/systemd/system/getty@tty1.service.d"
  cat >"$MR/etc/systemd/system/getty@tty1.service.d/autologin.conf" <<'EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin root --noclear %I $TERM
EOF
  # 2) 登录前就能看到的第一屏
  cat >"$MR/etc/issue" <<'EOF'

  ============================================================
   AI-Host-OS DEMO - headless only, no graphical desktop (Phase 3)
  ============================================================
   This is a TEXT console. No GNOME/KDE, no X11, no browser.
   root auto-logs in (no password) - demo image only.

   Try:  cat /ai/system/info        mount | grep /ai
         ls /ai/*                  systemd-analyze
         free -m                   dsh --version
   Browser pool (copy-paste):
         cat /ai/browser/pool
         echo '{"owner_task_id":"t01","url":"https://excalidraw.com"}' > /ai/browser/new_space; sleep 3; ls /ai/browser/spaces/
         sid=$(ls /ai/browser/spaces/ | head -1); echo '{"op":"snapshot"}' > "/ai/browser/spaces/$sid/ctl"; sleep 3; cat "/ai/browser/spaces/$sid/snapshot" | head -20
   Quit: poweroff

EOF
  cat >"$MR/etc/motd" <<'EOF'
AI-Host-OS DEMO  (text console only)
  cat /ai/system/info     host hardware + memory (real data, served over FUSE)
  cat /ai/tasks/summary   task board data (empty until Phase 2)
  mount | grep /ai        show the FUSE mount
  ls /ai/system /ai/tasks list the virtual tree
  systemd-analyze         boot timing
  free -m                 memory
  dsh --version           DeepSeek Harness (headless profile)
  poweroff                shut down (or just close the window)
EOF
  # 3) demo 绝不能带 CI 的采集/自动关机探针
  rm -f "$MR/etc/systemd/system/timers.target.wants/ai-ci-collect.timer"
  mkdir -p "$MR/etc/systemd/system/ai-ci-collect.timer.d"
  printf '[Unit]\nConditionPathExists=/nonexistent-demo-disabled\n' \
    >"$MR/etc/systemd/system/ai-ci-collect.timer.d/disabled.conf"
  # demo 让用户能直接敲浏览器命令：开机就拉起 ai-browserd（约 70MB，demo 专用）
  ln -sf /etc/systemd/system/ai-browserd.service \
    "$MR/etc/systemd/system/multi-user.target.wants/ai-browserd.service"
  # /work：AI 的任务工作区。tmpfiles.d 保证开机就有这个挂载点（/etc/tmpfiles.d/ai-work.conf），
  # 这里再落一份说明文件覆盖「ai-fused 没起来、FUSE 没挂上」的情况——
  # 不然用户在文件管理器里输 /work 只会看到空目录或被报 "directory is not valid"。
  # （ai-fused 挂上 FUSE 后看到的是它自己的空视图，空目录也算可进入。）
  mkdir -p "$MR/work"
  cat >"$MR/work/README.txt" <<'EOF'
/work —— AI 的任务工作区

当前还没有任务产出。AI 执行任务时，结果会出现在：
  /work/<任务号>/results/

在文件管理器里双击本目录里的任务号即可查看产物；
也可以点右下角 AI 胶囊，让 AI 直接给你做一件事。
EOF
  # ai-fused 正常起来后 /work 是 FUSE 挂载点，上面那份 README 会被挂载遮住；
  # 所以空任务池里也放一句说明（FUSE 视图直接读 /var/lib/ai-host/work）。
  # 只影响 demo/真机镜像；CI 镜像保持空池，免得压测断言被这份文件干扰。
  mkdir -p "$MR/var/lib/ai-host/work"
  cat >"$MR/var/lib/ai-host/work/说明.txt" <<'EOF'
AI 的任务工作区（/work）

这里现在是空的：还没有任务产出。
AI 跑完一个任务后，产物会出现在 /work/<任务号>/results/ 下。

想让 AI 干活：点右下角「AI 主机」胶囊，在「跟 AI 说」里写一句话。
EOF
fi

# ---- demo 也开 sshd（仅密钥）：demo-flow 需要热注入当前构建 ----
if [ "$DEMO" = "1" ]; then
  log "DEMO 变体：启用 sshd（仅公钥登录）供 demo-flow 注入"
  PUB="$WORK/hot/id_ed25519.pub"
  mkdir -p "$MR/root/.ssh"
  if [ -f "$PUB" ]; then cp -f "$PUB" "$MR/root/.ssh/authorized_keys"; fi
  chmod 700 "$MR/root/.ssh"; chmod 600 "$MR/root/.ssh/authorized_keys" 2>/dev/null || true
  mkdir -p "$MR/etc/ssh/sshd_config.d"
  cat >"$MR/etc/ssh/sshd_config.d/ai-demo.conf" <<'EOF'
PermitRootLogin prohibit-password
PasswordAuthentication no
PubkeyAuthentication yes
EOF
  mkdir -p "$MR/etc/systemd/system/multi-user.target.wants"
  ln -sf /usr/lib/systemd/system/ssh.service "$MR/etc/systemd/system/multi-user.target.wants/ssh.service"
fi

# ---- HOT 变体：给 hot.sh 热注入用，唯一区别是开了 sshd（仅密钥登录）----
if [ "$HOT" = "1" ]; then
  log "HOT 变体：启用 sshd（仅公钥登录）供 hot.sh rsync + 重启服务"
  PUB="$WORK/hot/id_ed25519.pub"
  mkdir -p "$MR/root/.ssh"
  if [ -f "$PUB" ]; then cp -f "$PUB" "$MR/root/.ssh/authorized_keys"; fi
  chmod 700 "$MR/root/.ssh"; chmod 600 "$MR/root/.ssh/authorized_keys" 2>/dev/null || true
  mkdir -p "$MR/etc/ssh/sshd_config.d"
  cat >"$MR/etc/ssh/sshd_config.d/ai-hot.conf" <<'EOF'
PermitRootLogin prohibit-password
PasswordAuthentication no
PubkeyAuthentication yes
ClientAliveInterval 15
EOF
  mkdir -p "$MR/etc/systemd/system/multi-user.target.wants"
  ln -sf /usr/lib/systemd/system/ssh.service "$MR/etc/systemd/system/multi-user.target.wants/ssh.service"
fi

# ---- 内存减法（三项，限时验证用；都不碰内核）----
# 1) 只留 tty1 getty，tty2-6 全部 mask（每个 getty 约 1-2MB，还省 fork）
mkdir -p "$MR/etc/systemd/system"
for vt in 2 3 4 5 6; do
  ln -sf /dev/null "$MR/etc/systemd/system/getty@tty${vt}.service"
done
# 2) resolved 关掉，DHCP 下发的 DNS 直接落到 /etc/resolv.conf（QEMU 用户网络固定 10.0.2.3）
rm -f "$MR/etc/systemd/system/multi-user.target.wants/systemd-resolved.service"
ln -sf /dev/null "$MR/etc/systemd/system/systemd-resolved.service"
printf 'nameserver 10.0.2.3\nnameserver 10.0.2.2\noptions timeout:2 attempts:2\n' >"$MR/resolv.conf.real"
# provisioned rootfs 里 /etc/resolv.conf 是指向 /run/systemd/resolve/stub-resolv.conf 的符号链接，
# 直接 printf 会写进 /run（tmpfs，开机就没了）→ 运行时 compos 为空、DNS 全断。
# 必须先删链接再落真实文件。
rm -f "$MR/etc/resolv.conf"
mv "$MR/resolv.conf.real" "$MR/etc/resolv.conf"

# 3) journald 上限按 RFC §3.1 兜底（配置在 os-image 里，这里再写一份保险）
mkdir -p "$MR/etc/systemd/journald.conf.d"
cat >"$MR/etc/systemd/journald.conf.d/99-ai-host-limits.conf" <<'EOF'
[Journal]
SystemMaxUse=32M
RuntimeMaxUse=16M
SystemMaxFileSize=8M
RuntimeMaxFileSize=8M
Compress=yes
EOF

# 内核与 initrd（取最高版本）
KVER="$(ls -1 "$MR"/boot/vmlinuz-* 2>/dev/null | sed 's#.*/vmlinuz-##' | sort -V | tail -1)"
[ -n "$KVER" ] || die "镜像里没有内核（/boot/vmlinuz-*）"
log "kernel=$KVER"
cp "$MR/boot/vmlinuz-$KVER" "$ME/vmlinuz"
[ -f "$MR/boot/initrd.img-$KVER" ] || die "缺少 initrd: /boot/initrd.img-$KVER"
cp "$MR/boot/initrd.img-$KVER" "$ME/initrd.img"

# ---- GRUB EFI 引导（A/B + grubenv 计数）----
# 为什么不用 systemd-boot：实测 v255 在本镜像里不执行 boot counting（条目计数不递减），
# 而回滚必须由引导器自己完成（失败发生在 initramfs 时，userspace 还没机会跑）。
GRUB_MODULES="part_gpt part_msdos fat ext2 normal linux search search_fs_uuid search_label configfile loadenv test echo all_video"
mkdir -p "$ME/EFI/BOOT" "$ME/boot/grub"
GRUB_SRC=/usr/lib/grub/x86_64-efi
[ -d "$GRUB_SRC" ] || GRUB_SRC="$(dirname "$(find /usr/lib/grub -name 'x86_64-efi' -type d 2>/dev/null | head -1)")/x86_64-efi"
EARLY="$WORK/build/grub-early.cfg"
cat >"$EARLY" <<EOF
search --no-floppy --label AIHOSTESP --set=root
set prefix=(\$root)/boot/grub
configfile \$prefix/grub.cfg
EOF

grub-mkimage -O x86_64-efi -o "$ME/EFI/BOOT/BOOTX64.EFI" \
  -p "/boot/grub" -c "$EARLY" $GRUB_MODULES \
  >"$LOGS/grub-mkimage.log" 2>&1 || { cat "$LOGS/grub-mkimage.log" >&2; die "grub-mkimage 失败"; }
log "GRUB EFI 生成: $(du -h "$ME/EFI/BOOT/BOOTX64.EFI" | cut -f1)"

BOOT_ARGS_COMMON="rw console=tty0 console=ttyS0,115200 systemd.show_status=1 loglevel=4"
[ "$DEMO" = "1" ] && BOOT_ARGS_COMMON="$BOOT_ARGS_COMMON video=1280x800"
if [ "${ROLLBACK_DRILL:-0}" = "1" ] || [ "${ROLLBACK_DRILL:-0}" = "2" ]; then
  # 演练盘：A 正常；B 在模式 1 里故意坏（root 指向不存在的分区），模式 2 里是好的
  B_ROOT="/dev/vda9"
  [ "${ROLLBACK_DRILL}" = "2" ] && B_ROOT="/dev/vda2"
  # 计数用字符串比较驱动，不依赖 GRUB 的算术展开：
  #   boot_counter=2 → 第 1 次试 B；=1 → 第 2 次试 B；其余（0）→ 落 A
  cat >"$ME/boot/grub/grub.cfg" <<EOF
set timeout=1
# prefix 已在 early.cfg 里设成 (\$root)/boot/grub，所以 load_env 默认就读这里的 grubenv
load_env
if [ "\$boot_success" != "1" ]; then
  if [ "\$boot_counter" = "2" ]; then
    set boot_counter=1
    save_env boot_counter
    set default=B
  elif [ "\$boot_counter" = "1" ]; then
    set boot_counter=0
    save_env boot_counter
    set default=B
  else
    set default=A
  fi
else
  set default=A
fi

menuentry 'AI Host OS slot A' --id=A {
  linux /vmlinuz root=/dev/vda2 $BOOT_ARGS_COMMON ai_slot=A
  initrd /initrd.img
}

menuentry 'AI Host OS slot B' --id=B {
  linux /vmlinuz root=$B_ROOT $BOOT_ARGS_COMMON ai_slot=B
  initrd /initrd.img
}
EOF
  # grubenv 必须是 1024 字节的合法环境块，手写文本 GRUB 会当无效块（load_env 失败→永远走 A）
  grub-editenv "$ME/boot/grub/grubenv" create
  grub-editenv "$ME/boot/grub/grubenv" set boot_success=0 boot_counter=2
  log "回滚演练布局：B root=$B_ROOT，grubenv boot_success=0 boot_counter=2"
else
  cat >"$ME/boot/grub/grub.cfg" <<EOF
set timeout=1
set default=A

menuentry 'AI Host OS CI' --id=A {
  linux /vmlinuz root=/dev/vda2 $BOOT_ARGS_COMMON ai_slot=A
  initrd /initrd.img
}
EOF
  # 正常运行：标记为已成功，引导器不再消耗任何计数
  grub-editenv "$ME/boot/grub/grubenv" create
  grub-editenv "$ME/boot/grub/grubenv" set boot_success=1 boot_counter=-1
fi

cat >"$MR/etc/fstab" <<EOF
LABEL=AIHOSTROOT  /          ext4  defaults,noatime        0 1
LABEL=AIHOSTESP   /boot/efi  vfat  umask=0077              0 1
EOF

log "卸载并收尾"
set +e
umount "$ME" 2>/dev/null
umount "$MR" 2>/dev/null
if [ -n "${LOOP:-}" ]; then losetup -d "$LOOP" 2>/dev/null || true; fi
trap - EXIT
set -e

sync
echo "$CUR_HASH" > "$HASH_FILE"
log "镜像构建完成: $DISK_IMG ($(du -h --apparent-size "$DISK_IMG" | cut -f1) 表观, $(du -h "$DISK_IMG" | cut -f1) 实占)"
echo "$DISK_IMG"
