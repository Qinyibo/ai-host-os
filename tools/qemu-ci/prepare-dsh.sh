#!/usr/bin/env bash
# 在 ai-host-build 里准备 Node 24 + @deepseek-ai/dsh（离线可复现），并探测 CLI 能力。
# 产物放 /srv/ai-host-os/artifacts/，之后打进镜像。
set -euo pipefail
source "$(dirname "$0")/lib.sh"

ART="$WORK/artifacts"
NODE_DIR="$ART/node"
DSH_DIR="$ART/dsh"
DSH_VERSION="${DSH_VERSION:-0.2.2-rc.5}"

mkdir -p "$ART"

# 1) Node 24（nodejs.org 可达，直接取官方 linux-x64 tarball）
if [ -x "$NODE_DIR/bin/node" ] && "$NODE_DIR/bin/node" --version | grep -q '^v24'; then
  log "复用 Node: $("$NODE_DIR/bin/node" --version)"
else
  NODE_VER=$(curl -sS https://nodejs.org/dist/index.json \
    | python3 -c 'import json,sys; vs=[v["version"] for v in json.load(sys.stdin) if v["version"].startswith("v24.") and v.get("lts")]; print(vs[0])')
  log "下载 Node $NODE_VER"
  rm -f "$ART"/node-*.tar.xz
  curl -sSL -o "$ART/node.tar.xz" "https://nodejs.org/dist/${NODE_VER}/node-${NODE_VER}-linux-x64.tar.xz"
  rm -rf "$NODE_DIR"
  mkdir -p "$NODE_DIR"
  tar -xJf "$ART/node.tar.xz" -C "$NODE_DIR" --strip-components=1
  rm -f "$ART/node.tar.xz"
fi
export PATH="$NODE_DIR/bin:$PATH"
node --version
npm --version

# 2) 安装 dsh（锁版本，只用生产依赖）
if [ -f "$DSH_DIR/node_modules/@deepseek-ai/dsh/package.json" ]; then
  log "复用已安装的 dsh"
else
  log "npm install @deepseek-ai/dsh@$DSH_VERSION"
  rm -rf "$DSH_DIR"
  mkdir -p "$DSH_DIR"
  cd "$DSH_DIR"
  cat >package.json <<EOF
{"name":"ai-host-dsh","private":true,"version":"0.0.0","dependencies":{"@deepseek-ai/dsh":"$DSH_VERSION"}}
EOF
  npm install --omit=dev --no-audit --no-fund --loglevel=error
fi

echo
echo "== 安装结果 =="
node -e 'const p=require(process.argv[1]);console.log("name",p.name,"version",p.version,"bin",JSON.stringify(p.bin),"engines",JSON.stringify(p.engines))' \
  "$DSH_DIR/node_modules/@deepseek-ai/dsh/package.json"
du -sh "$DSH_DIR" "$NODE_DIR"

echo
echo "== dsh --version =="
"$DSH_DIR/node_modules/.bin/dsh" --version 2>&1 | head -5 || true

echo
echo "== dsh --help =="
"$DSH_DIR/node_modules/.bin/dsh" --help 2>&1 | head -60 || true
