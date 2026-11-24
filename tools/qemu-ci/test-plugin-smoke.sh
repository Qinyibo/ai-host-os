#!/usr/bin/env bash
# 在 ai-host-build 里对真实 FUSE 挂载跑 dsh 插件自检（不需要 dsh 本体）。
set -euo pipefail
source "$(dirname "$0")/lib.sh"

BIN="${BIN:-$WORK/artifacts/rust-target/release/ai-fused}"
MP="${MP:-$WORK/build/ai-plugin-mnt}"
PLUGIN="$REPO/services/dsh-plugins/plugin-fuse-os"

command -v node >/dev/null || die "没有 node，先 apt-get install nodejs"
[ -x "$BIN" ] || die "没有 ai-fused 二进制: $BIN"

mkdir -p "$MP"
cleanup() { set +e; umount "$MP" 2>/dev/null; pkill -f "$BIN $MP" 2>/dev/null; }
trap cleanup EXIT

"$BIN" "$MP" >"$LOGS/ai-fused-plugin.log" 2>&1 &
for _ in $(seq 1 50); do mountpoint -q "$MP" && break; sleep 0.1; done
mountpoint -q "$MP" || { tail -10 "$LOGS/ai-fused-plugin.log"; die "挂载失败"; }

echo "node $(node --version)"
AI_ROOT="$MP" node "$PLUGIN/smoke.mjs"
RC=$?
echo "SMOKE_EXIT=$RC"
exit $RC
