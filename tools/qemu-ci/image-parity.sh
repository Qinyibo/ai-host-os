#!/usr/bin/env bash
# image-parity.sh —— 证明「镜像 = 仓库」：离线把 demo 镜像的根分区只读挂上，
# 逐个比对 UI / 桌面脚本 / 两个 Rust 二进制的 sha256，并打印对照表。
#
# 为什么需要：2026-11-27 的用户视角走查发现，之前所有验收都跑在 demo-flow 的热注入之上，
# .img 开机看到的其实是旧界面。这个脚本是「发布物和证据一致」的硬证据，
# 发布前跑一次，任何一行 != 都不许交。
#
# 用法: bash tools/qemu-ci/image-parity.sh [镜像路径]
set -uo pipefail
source "$(dirname "$0")/lib.sh"

IMG="${1:-$IMAGES/ai-host-os-demo.img}"
MNT="$WORK/build/parity-mnt"
[ -f "$IMG" ] || die "没有镜像: $IMG"
need losetup

mkdir -p "$MNT"
LOOP=""
cleanup() {
  set +e
  mountpoint -q "$MNT" && umount "$MNT"
  [ -n "$LOOP" ] && losetup -d "$LOOP"
}
trap cleanup EXIT

LOOP="$(losetup -f --show -P "$IMG")" || die "losetup 失败"
for _ in $(seq 1 20); do [ -b "${LOOP}p2" ] && break; sleep 0.3; done
mount -o ro "${LOOP}p2" "$MNT" || die "只读挂载失败: ${LOOP}p2"
log "镜像已只读挂载：$IMG → $MNT"

fail=0
row() { # row <描述> <镜像内路径> <仓库路径>
  local desc="$1" in_img="$2" in_repo="$3" a b
  if [ ! -f "$MNT$in_img" ]; then echo "  MISSING  $desc  镜像里没有 $in_img"; fail=1; return; fi
  if [ ! -f "$in_repo" ]; then echo "  MISSING  $desc  仓库里没有 $in_repo"; fail=1; return; fi
  a=$(sha256sum "$MNT$in_img" | cut -d' ' -f1)
  b=$(sha256sum "$in_repo" | cut -d' ' -f1)
  if [ "$a" = "$b" ]; then
    printf "  OK      %-28s %s\n" "$desc" "$a"
  else
    printf "  DIFF    %-28s 镜像=%s 仓库=%s\n" "$desc" "${a:0:16}" "${b:0:16}"
    fail=1
  fi
}

echo "== UI 资产 =="
for f in index.html app.css app.js pinyin-table.js; do
  row "ui/$f" "/usr/share/ai-host/ui/$f" "$REPO/os-image/ui/$f"
done
echo "== 桌面脚本 =="
row "ai-shell-kiosk.sh"   "/usr/local/lib/ai-host/ai-shell-kiosk.sh"   "$REPO/os-image/bin/ai-shell-kiosk.sh"
row "ai-shell-window.sh"  "/usr/local/lib/ai-host/ai-shell-window.sh"  "$REPO/os-image/bin/ai-shell-window.sh"
row "ai-panel.sh"         "/usr/local/lib/ai-host/ai-panel.sh"         "$REPO/os-image/bin/ai-panel.sh"
echo "== Rust 二进制 =="
row "ai-desktop" "/usr/local/bin/ai-desktop" "$WORK/artifacts/rust-target/release/ai-desktop"
row "ai-fused"   "/usr/local/bin/ai-fused"   "$WORK/artifacts/rust-target/release/ai-fused"
echo "== /work 起步文件 =="
ls -l "$MNT/var/lib/ai-host/work" 2>/dev/null | sed 's/^/  /'
[ -f "$MNT/etc/tmpfiles.d/ai-work.conf" ] && echo "  OK      tmpfiles.d/ai-work.conf 在" || { echo "  MISSING tmpfiles.d/ai-work.conf"; fail=1; }
grep -q user_allow_other "$MNT/etc/fuse.conf" 2>/dev/null && echo "  OK      /etc/fuse.conf 含 user_allow_other" || { echo "  MISSING /etc/fuse.conf 的 user_allow_other"; fail=1; }

echo
if [ "$fail" = "0" ]; then
  log "PASS 镜像与仓库逐文件一致（$IMG）"
else
  log "FAIL 镜像与仓库不一致（见上面 DIFF/MISSING）"
  exit 1
fi
