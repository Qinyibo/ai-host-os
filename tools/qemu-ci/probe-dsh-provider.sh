#!/usr/bin/env bash
# 探测 dsh 的 provider / 端点可配置性：能不能指向自定义 base URL。
set -uo pipefail
ART=/srv/ai-host-os/artifacts
export PATH="$ART/node/bin:/usr/bin:/bin:$PATH"
export DSH_HOME="$ART/dsh-home"
DSH="$ART/dsh/node_modules/.bin/dsh"

echo "== profiles/headless 目录 =="
find "$DSH_HOME/profiles/headless" -maxdepth 2 -type f 2>/dev/null | head -20
echo
echo "== 内容 =="
for f in $(find "$DSH_HOME/profiles/headless" -maxdepth 2 -type f 2>/dev/null | head -5); do
  echo "--- $f ---"; head -40 "$f"
done

echo
echo "== dsh-llm 里找 baseURL / endpoint / apiKey 配置键 =="
grep -rlE 'baseURL|baseUrl|base_url|endpoint' "$ART/dsh/node_modules/@deepseek-ai/dsh-llm" 2>/dev/null | head -5
grep -rhoE '"(baseURL|baseUrl|base_url|endpoint|apiKey|api_key)"' \
  "$ART/dsh/node_modules/@deepseek-ai/dsh-llm" 2>/dev/null | sort | uniq -c | head

echo
echo "== deepseek provider 插件里的可配项 =="
grep -rlE 'deepseek-official' "$ART/dsh/node_modules/@deepseek-ai" --include='*.js' 2>/dev/null | head -8
