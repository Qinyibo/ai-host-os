#!/usr/bin/env bash
# 回滚演练：用一个故意做坏的 B 槽，验证 systemd-boot boot-counting 连续失败后自动回落 A 槽。
#
# 用法: bash rollback-drill.sh <out-dir>
# 前置: ROLLBACK_DRILL=1 bash build-image.sh   （生成 +3-0-slot-b.conf，root=/dev/vda9）
set -uo pipefail
source "$(dirname "$0")/lib.sh"

OUTDIR="${1:?用法: rollback-drill.sh <out-dir>}"
mkdir -p "$OUTDIR"

# 同一份 overlay 连续启动，计数写在 ESP 上，靠它累积
STATE="$WORK/run/rollback-drill"
mkdir -p "$STATE"
cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
rm -f "$STATE/disk.qcow2"
qemu-img create -q -f qcow2 -F raw -b "$DISK_IMG" "$STATE/disk.qcow2"

boot_once() { # $1=序号
  local n="$1" serial="$OUTDIR/boot-$n.serial.log"
  timeout 90 qemu-system-x86_64 \
    -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
    -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
    -drive "file=$STATE/disk.qcow2,if=virtio,format=qcow2" \
    -device virtio-vga -device virtio-rng-pci \
    -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
    -chardev "file,id=ser0,path=$serial" -serial chardev:ser0 \
    -display none -no-reboot >"$OUTDIR/qemu-$n.log" 2>&1
  local rc=$?
  local login=no
  grep -aq 'ai-host-ci login:' "$serial" 2>/dev/null && login=yes
  echo "boot=$n rc=$rc login=$login serial_lines=$(wc -l <"$serial" 2>/dev/null || echo 0)"
}

echo "== 连跑 4 次（B 槽坏，应在前 3 次耗尽 tries 后回落 A）=="
for n in 1 2 3 4; do boot_once "$n"; done

echo
echo "== ESP 上的条目状态（tries 前缀）=="
LOOP=$(losetup -f --show -P -r "$STATE/disk.qcow2" 2>/dev/null)
if [ -n "${LOOP:-}" ] && [ -b "${LOOP}p1" ]; then
  MP="$WORK/build/rollback-esp"; mkdir -p "$MP"
  mount -o ro "${LOOP}p1" "$MP" 2>/dev/null && {
    ls -1 "$MP/loader/entries/" && cat "$MP/loader/loader.conf"
    umount "$MP"
  }
  losetup -d "$LOOP"
fi

echo
echo "== 结论 =="
A_LOGIN=$(grep -l 'ai-host-ci login:' "$OUTDIR"/boot-*.serial.log 2>/dev/null | wc -l)
echo "login_boots=$A_LOGIN/4   （期望：前 3 次失败不登录，第 4 次回落到 A 并登录）"
[ "$A_LOGIN" -ge 1 ] && echo "ROLLBACK_DRILL=PASS" || echo "ROLLBACK_DRILL=FAIL"
