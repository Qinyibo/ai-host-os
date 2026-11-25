#!/usr/bin/env bash
# 直接给已存在的 demo 镜像打补丁：更新 /etc/issue 三条命令 + 开启 ai-browserd 自启
# （重建镜像太贵，这里只改 demo 镜像，不动 CI 镜像）
set -euo pipefail
source "$(dirname "$0")/lib.sh"

IMG="$IMAGES/ai-host-os-demo.img"
[ -f "$IMG" ] || die "没有 $IMG"
LOOP=$(losetup -f --show -P "$IMG")
MP="$WORK/build/demo-patch"
mkdir -p "$MP"
cleanup() { set +e; umount "$MP" 2>/dev/null; losetup -d "$LOOP" 2>/dev/null; }
trap cleanup EXIT
for _ in $(seq 1 20); do [ -b "${LOOP}p2" ] && break; sleep 0.2; done
mount "${LOOP}p2" "$MP"

cat >"$MP/etc/issue" <<'EOF'

  ============================================================
   AI-Host-OS DEMO - headless only, no graphical desktop (Phase 3)
  ============================================================
   This is a TEXT console. No GNOME/KDE, no X11, no browser.
   root auto-logs in (no password) - demo image only.

   Basic:
         cat /ai/system/info        mount | grep /ai      free -m
         systemd-analyze            dsh --version         poweroff

   Browser pool (copy-paste, run in order):
         cat /ai/browser/pool
         echo '{"owner_task_id":"t01","url":"https://excalidraw.com"}' > /ai/browser/new_space; sleep 3; ls /ai/browser/spaces/
         sid=$(ls /ai/browser/spaces/ | head -1); echo '{"op":"snapshot"}' > "/ai/browser/spaces/$sid/ctl"; sleep 3
         cat "/ai/browser/spaces/$sid/snapshot" | head -20

EOF

ln -sf /etc/systemd/system/ai-browserd.service "$MP/etc/systemd/system/multi-user.target.wants/ai-browserd.service"
sync
umount "$MP"
losetup -d "$LOOP"
trap - EXIT
log "demo 镜像已打补丁：$IMG"
