#!/usr/bin/env bash
# 在 ai-host-build 里本地验证 ai-fused：挂载 → 读 → 过 schema → 卸载。
# 不需要启动 QEMU，用来快速迭代。
set -euo pipefail
source "$(dirname "$0")/lib.sh"

BIN="${BIN:-/srv/ai-host-os/artifacts/rust-target/release/ai-fused}"
MP="${MP:-/srv/ai-host-os/build/ai-mnt}"
[ -x "$BIN" ] || die "没有二进制: $BIN（先 cargo build --release -p ai-fused）"

mkdir -p "$MP"
cleanup() { set +e; umount "$MP" 2>/dev/null; }
trap cleanup EXIT

echo "== mount =="
"$BIN" "$MP" >"$LOGS/ai-fused.log" 2>&1 &
for _ in $(seq 1 50); do mountpoint -q "$MP" && break; sleep 0.1; done
mountpoint -q "$MP" || { tail -20 "$LOGS/ai-fused.log"; die "挂载失败"; }
echo "mounted at $MP"
find "$MP" -maxdepth 2 | sort

echo
echo "== /ai/system/info =="
cat "$MP/system/info" | head -40

check() { # $1=virtual path  $2=file under mount
  printf '%-22s ' "$1"
  if python3 "$REPO/schemas/validate.py" --path "$1" --file "$2" >/tmp/v.out 2>&1; then
    echo PASS
  else
    echo FAIL; cat /tmp/v.out
  fi
}

echo
echo "== schema 校验（只读面）=="
check /ai/system/info "$MP/system/info"
check /ai/system/power "$MP/system/power"
check /ai/system/network "$MP/system/network"
check /ai/tasks/summary "$MP/tasks/summary"
check /ai/browser/pool "$MP/browser/pool"

echo
echo "== 写入必须被拒绝（EROFS）=="
if ( echo x > "$MP/tasks/new" ) 2>/tmp/w.err; then
  echo "FAIL: 写入竟然成功了"
else
  echo "PASS: $(cat /tmp/w.err)"
fi

echo
echo "== /ai/tasks/summary =="
cat "$MP/tasks/summary"

cleanup
trap - EXIT
pkill -f "$BIN $MP" 2>/dev/null || true
echo
echo "本地验证完成"
