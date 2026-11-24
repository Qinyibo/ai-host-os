#!/usr/bin/env bash
# 检查 Playwright chromium headless shell 的缺失库（为镜像准备依赖清单）。
set -uo pipefail
BIN=/root/.cache/ms-playwright/chromium_headless_shell-1148/chrome-linux/headless_shell
[ -x "$BIN" ] || { echo "missing $BIN"; ls "$(dirname "$BIN")" 2>/dev/null; exit 1; }
echo "== binary =="; ls -lh "$BIN"
echo "== 目录体积 =="; du -sh "$(dirname "$BIN")"
echo "== missing libs =="
ldd "$BIN" 2>/dev/null | grep 'not found' || echo "(none)"
echo "== 依赖库总数 =="; ldd "$BIN" 2>/dev/null | wc -l
echo "== 关键库是否存在 =="
for l in libnss3.so libatk-1.0.so.0 libatk-bridge-2.0.so.0 libcups.so.2 libdrm.so.2 \
         libxkbcommon.so.0 libgbm.so.1 libXcomposite.so.1 libXdamage.so.1 libXrandr.so.2 \
         libasound.so.2 libpango-1.0.so.0 libcairo.so.2 libnspr4.so; do
  ok=$(ldconfig -p 2>/dev/null | grep -c "$l")
  echo "$l=$ok"
done
