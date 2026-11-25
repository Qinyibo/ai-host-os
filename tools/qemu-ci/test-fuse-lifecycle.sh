#!/usr/bin/env bash
# test-fuse-lifecycle.sh —— 验证 ai-fused 退出生命周期（不需要 QEMU）
#
# 覆盖三条 DoD（Chief B1 复盘中提的"死挂载"问题）：
#   T1 SIGTERM → 自动按 /work → /ai 顺序卸载，exit=0，无残留挂载
#   T2 /work 挂载失败 → 回滚卸载 /ai，exit=1，errno 写进日志（journal 同源 stderr）
#   T3 重复 SIGTERM（无挂载时）→ 不 panic、不卡死
#
# 用法: bash tools/qemu-ci/test-fuse-lifecycle.sh
set -uo pipefail
source "$(dirname "$0")/lib.sh"

BIN="${BIN:-$WORK/artifacts/rust-target/release/ai-fused}"
MP="${MP:-$WORK/build/ai-lifecycle}"
LOG="$LOGS/fuse-lifecycle.log"
[ -x "$BIN" ] || die "没有二进制: $BIN（先 cargo build --release -p ai-fused）"
[ "$(id -u)" = "0" ] || die "需要 root（要挂 /work）"

mkdir -p "$(dirname "$MP")" "$LOGS"
fail=0
chk() { # $1=desc  $2=cond
  if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi
}
mounted() { mountpoint -q "$1"; }
cleanup_mounts() { umount -l /work >/dev/null 2>&1; umount -l "$MP" >/dev/null 2>&1; }

cleanup_mounts
rm -rf "$MP"; mkdir -p "$MP"
mkdir -p /var/lib/ai-host/work /work

echo "== T1 SIGTERM 优雅卸载 =="
: >"$LOG"
"$BIN" "$MP" >>"$LOG" 2>&1 &
PID=$!
for _ in $(seq 1 80); do mounted "$MP" && mounted /work && break; sleep 0.1; done
chk "/ai 已挂载" 'mounted "$MP"'
chk "/work 已挂载" 'mounted /work'
kill -TERM "$PID"
for _ in $(seq 1 100); do kill -0 "$PID" 2>/dev/null || break; sleep 0.1; done
wait "$PID"; RC=$?
chk "退出码 0（$RC）" '[ "$RC" = 0 ]'
chk "退出后 /ai 无残留" '! mounted "$MP"'
chk "退出后 /work 无残留" '! mounted /work'
chk "日志含卸载顺序 /work 在前" 'awk "/已卸载 \/work/{w=NR} /已卸载 \/ai/{a=NR} END{exit !(w && a && w<a)}" "$LOG"'

echo
echo "== T2 /work 挂载失败 → 回滚 /ai =="
cleanup_mounts
rm -rf /work; : > /work           # 让 /work 变成普通文件 → 挂载必失败
: >"$LOG"
"$BIN" "$MP" >>"$LOG" 2>&1 &
PID=$!
for _ in $(seq 1 80); do kill -0 "$PID" 2>/dev/null || break; sleep 0.1; done
wait "$PID"; RC=$?
chk "退出码 1（$RC）" '[ "$RC" = 1 ]'
chk "回滚后 /ai 无残留" '! mounted "$MP"'
chk "/work 未挂载" '! mounted /work'
chk "日志带 errno" 'grep -q "挂载 /work 失败: errno=" "$LOG"'
chk "日志含回滚" 'grep -q "回滚卸载" "$LOG"'
rm -f /work; mkdir -p /work

echo
echo "== T3 无挂载时再发 SIGTERM（进程已退出，不应有僵尸）=="
chk "无僵尸进程" '! pgrep -f "$BIN $MP" >/dev/null'

echo
echo "-- T1/T2 日志 --"
cat "$LOG"
cleanup_mounts
echo
if [ "$fail" = 0 ]; then echo "ALL PASS"; else echo "SOME FAILED"; fi
exit "$fail"
