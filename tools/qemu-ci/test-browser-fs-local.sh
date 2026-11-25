#!/usr/bin/env bash
# 本地验证 /ai/browser 路径是否真的挂出来（不需要 QEMU）。
set -uo pipefail
source "$(dirname "$0")/lib.sh"
BIN="${BIN:-$WORK/artifacts/rust-target/release/ai-fused}"
MP="${MP:-$WORK/build/ai-p2}"
mkdir -p "$MP"
cleanup() { set +e; umount "$MP" 2>/dev/null; pkill -f "ai-fused $MP" 2>/dev/null; }
trap cleanup EXIT
[ -x "$BIN" ] || die "没有 $BIN"

"$BIN" "$MP" >/tmp/ai-p2.log 2>&1 &
for _ in $(seq 1 50); do mountpoint -q "$MP" && break; sleep 0.1; done
mountpoint -q "$MP" || { cat /tmp/ai-p2.log; die "挂载失败"; }

echo "== /ai/browser =="
ls -la "$MP/browser" 2>&1
echo "== pool =="
cat "$MP/browser/pool" 2>&1
echo "== spaces =="
ls -la "$MP/browser/spaces" 2>&1
echo "== 写 new_space（无 daemon，预期 ETIMEDOUT 或 EROFS）=="
( printf '{"mode":"headless","url":"https://example.com"}' > "$MP/browser/new_space" ) 2>/tmp/newwrite.err
echo "write_rc=$? err=$(tr '\n' '|' </tmp/newwrite.err)"
echo "== 写只读文件（预期 EROFS）=="
( printf 'x' > "$MP/system/info" ) 2>/tmp/ro.err
echo "ro_rc=$? err=$(tr '\n' '|' </tmp/ro.err)"
