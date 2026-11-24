#!/usr/bin/env bash
# 探测 Day4–5 需要的工具链与网络：rust/cargo、crates.io、npm registry、fuse 开发库。
set -uo pipefail
echo "== toolchain =="
for t in cargo rustc gcc pkg-config node npm; do
  if command -v "$t" >/dev/null 2>&1; then
    printf '%-10s %s\n' "$t" "$("$t" --version 2>&1 | head -1)"
  else
    printf '%-10s MISSING\n' "$t"
  fi
done
echo
echo "== fuse libs =="
ls /usr/include/fuse3 2>/dev/null | head -3 || echo "no fuse3 headers"
pkg-config --modversion fuse3 2>/dev/null || echo "pkg-config fuse3: n/a"
echo
echo "== network =="
for u in https://static.crates.io/crates/fuser/fuser-0.15.1.crate \
         https://index.crates.io/config.json \
         https://registry.npmjs.org/ \
         https://quay.io/v2/ ; do
  code=$(timeout 12 curl -s -o /dev/null -w '%{http_code}' "$u" 2>/dev/null || echo timeout)
  printf '%-55s %s\n' "$u" "$code"
done
