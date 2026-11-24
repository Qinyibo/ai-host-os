#!/usr/bin/env bash
# 探测 dsh 官方 npm 包与 Node 22 获取渠道。
set -uo pipefail
echo "== @deepseek-ai/dsh =="
timeout 40 npm view @deepseek-ai/dsh --json 2>&1 | head -40
echo
echo "== 可用版本 =="
timeout 30 npm view @deepseek-ai/dsh versions --json 2>&1 | tail -5
echo
echo "== engines / bin =="
timeout 30 npm view @deepseek-ai/dsh engines bin dist-tags 2>&1 | head -20
echo
echo "== nodejs.org 可达性 =="
timeout 15 curl -sI https://nodejs.org/dist/index.json -o /dev/null -w 'nodejs.org=%{http_code}\n'
timeout 15 curl -s -o /dev/null -w 'npmmirror=%{http_code}\n' https://registry.npmmirror.com/
