#!/usr/bin/env bash
# GRUB + grubenv 的 A/B 回滚演练（Phase 2 DoD）
#
# 演练 A（坏槽回滚）：
#   ROLLBACK_DRILL=1 构建镜像 → A 正常、B 的 root 指向不存在的分区、grubenv boot_success=0 boot_counter=2
#   连跑 3 次：第 1、2 次落 B（initramfs 失败），第 3 次必须落 A 并进 userspace
#   结束后断言：grubenv boot_success=1 boot_counter=-1；总启动次数 <=3
#
# 演练 B（成功路径不误回滚）：
#   ROLLBACK_DRILL=2 构建镜像 → B 也指向有效 root
#   启动 1 次：必须落 B、进 userspace，并标记 boot_success=1（不回退）
#
# 用法: bash rollback-drill.sh [out-dir]
set -uo pipefail
source "$(dirname "$0")/lib.sh"

OUTDIR="${1:-$OUT_DIR/rollback-$(new_run_id)}"
mkdir -p "$OUTDIR"
DRILL_IMG="$IMAGES/ai-host-os-drill.img"
STATE="$WORK/run/rollback-drill"
mkdir -p "$STATE"

build_drill() { # $1 = 1|2
  if [ "${SKIP_BUILD:-0}" = "1" ] && [ "$1" = "1" ]; then
    log "跳过演练镜像构建（SKIP_BUILD=1），直接用 $DRILL_IMG"
    return 0
  fi
  log "构建演练镜像（ROLLBACK_DRILL=$1）"
  ROLLBACK_DRILL="$1" bash "$QCI/build-image.sh" >"$OUTDIR/build-drill-$1.txt" 2>&1 \
    || { tail -20 "$OUTDIR/build-drill-$1.txt" >&2; die "演练镜像构建失败"; }
}

boot_once() { # $1=序号 $2=overlay $3=serial 输出路径
  local n="$1" overlay="$2" serial="$3"
  local vars="$STATE/OVMF_VARS-$n.fd"
  cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$vars"
  timeout 75 qemu-system-x86_64 \
    -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
    -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,unit=1,file="$vars" \
    -drive "file=$overlay,if=virtio,format=qcow2" \
    -device virtio-vga -device virtio-rng-pci \
    -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
    -chardev "file,id=ser0,path=$serial" -serial chardev:ser0 \
    -display none -no-reboot >"$OUTDIR/qemu-boot-$n.log" 2>&1
}

esp_env() { # 从 overlay 里读 grubenv
  local overlay="$1" raw="$STATE/esp.raw" mp="$STATE/esp"
  qemu-img convert -O raw "$overlay" "$raw" >/dev/null 2>&1
  local loop; loop=$(losetup -f --show -P "$raw")
  sleep 1
  mkdir -p "$mp"
  if mount -o ro "${loop}p1" "$mp" 2>/dev/null; then
    grub-editenv "$mp/boot/grub/grubenv" list 2>/dev/null
    umount "$mp"
  fi
  losetup -d "$loop" 2>/dev/null
  rm -rf "$raw"
}

slot_of() { # 优先用 guest 里 collect 打的 boot_slot；失败启动则按 ALERT 推断
  local f="$1"
  local s
  s=$(grep -ao 'boot_slot=[AB]' "$f" 2>/dev/null | head -1 | cut -d= -f2)
  if [ -z "$s" ]; then
    if grep -aq 'vda9 does not exist' "$f" 2>/dev/null; then s="B"; fi
  fi
  echo "$s"
}

reached_userspace() {
  grep -aq 'boot_slot=[AB]' "$1" 2>/dev/null
}

# ---------------- 演练 A：坏槽回滚 ----------------
build_drill 1
# 关键：演练必须基于 drill 镜像，否则跑的是普通 CI 镜像（单槽、没有计数）
DISK_IMG="$DRILL_IMG"
rm -f "$STATE/disk-a.qcow2"
qemu-img create -q -f qcow2 -F raw -b "$DISK_IMG" "$STATE/disk-a.qcow2"

BOOTS=0
declare -a SLOTS=() USERS=()
for n in 1 2 3; do
  BOOTS=$((BOOTS + 1))
  boot_once "$n" "$STATE/disk-a.qcow2" "$OUTDIR/boot-$n.serial.log"
  slot=$(slot_of "$OUTDIR/boot-$n.serial.log")
  if reached_userspace "$OUTDIR/boot-$n.serial.log"; then users=yes; else users=no; fi
  SLOTS+=("${slot:-?}"); USERS+=("$users")
  echo "boot=$n slot=${slot:-?} userspace=$users alerts=$(grep -ac 'ALERT!' "$OUTDIR/boot-$n.serial.log" 2>/dev/null || echo 0)"
done

ENV_A=$(esp_env "$STATE/disk-a.qcow2" | tr '\n' ' ')
echo "grubenv_after=$ENV_A"
bs=$(echo "$ENV_A" | sed -n 's/.*boot_success=\([-0-9]*\).*/\1/p')
bc=$(echo "$ENV_A" | sed -n 's/.*boot_counter=\([-0-9]*\).*/\1/p')
FINAL_SLOT="${SLOTS[2]:-}"

FELL_BACK=false
[ "$FINAL_SLOT" = "A" ] && [ "${USERS[2]}" = "yes" ] && FELL_BACK=true

# ---------------- 演练 B：成功路径不误回滚 ----------------
build_drill 2
rm -f "$STATE/disk-b.qcow2"
qemu-img create -q -f qcow2 -F raw -b "$DISK_IMG" "$STATE/disk-b.qcow2"
boot_once 1 "$STATE/disk-b.qcow2" "$OUTDIR/boot-good.serial.log"
SLOT_GOOD=$(slot_of "$OUTDIR/boot-good.serial.log")
reached_userspace "$OUTDIR/boot-good.serial.log" && GOOD_USERS=yes || GOOD_USERS=no
ENV_B=$(esp_env "$STATE/disk-b.qcow2" | tr '\n' ' ')
echo "good_path_slot=${SLOT_GOOD:-?} userspace=$GOOD_USERS grubenv=$ENV_B"
gb=$(echo "$ENV_B" | sed -n 's/.*boot_success=\([-0-9]*\).*/\1/p')

# ---------------- 结论 ----------------
cat >"$OUTDIR/rollback.json" <<EOF
{
  "drill_boots": $BOOTS,
  "slots": [$(printf '"%s",' "${SLOTS[@]}" | sed 's/,$//')],
  "userspace_reached": ["${USERS[0]}", "${USERS[1]}", "${USERS[2]}"],
  "fell_back": $FELL_BACK,
  "final_entry": "${FINAL_SLOT}",
  "boot_success": "${bs:-}",
  "boot_counter": "${bc:-}",
  "success_path": {
    "slot": "${SLOT_GOOD:-}",
    "userspace_reached": "$GOOD_USERS",
    "boot_success": "${gb:-}"
  }
}
EOF

echo
echo "==== 演练结果 ===="
cat "$OUTDIR/rollback.json"

PASS=1
[ "$BOOTS" -le 3 ] || { echo "FAIL 启动次数 $BOOTS > 3"; PASS=0; }
[ "$FELL_BACK" = "true" ] || { echo "FAIL 第 3 次没有回落 A 并进入 userspace"; PASS=0; }
[ "$bs" = "1" ] || { echo "FAIL 回滚后 boot_success=$bs（应为 1）"; PASS=0; }
[ "$bc" = "-1" ] || { echo "FAIL 回滚后 boot_counter=$bc（应为 -1）"; PASS=0; }
[ "$SLOT_GOOD" = "B" ] || { echo "FAIL 成功路径没有停在 B（slot=$SLOT_GOOD）"; PASS=0; }
[ "$GOOD_USERS" = "yes" ] || { echo "FAIL 成功路径没有进 userspace"; PASS=0; }
[ "$gb" = "1" ] || { echo "FAIL 成功路径 boot_success=$gb（应为 1）"; PASS=0; }

[ "$PASS" = "1" ] && { echo "ROLLBACK_DRILL=PASS"; exit 0; } || { echo "ROLLBACK_DRILL=FAIL"; exit 1; }
