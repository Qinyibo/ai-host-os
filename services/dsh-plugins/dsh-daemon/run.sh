#!/bin/bash
# dsh-daemon 监督脚本（Phase 1 桥接版）
#
# 职责：把 dsh 跑成常驻进程，从队列文件取任务，结果写回结构化文件。
# 队列与结果都放在 /var/lib/ai-host/dsh/，不碰 /ai（写入面 Phase 2 才开放）。
#
# 设计约束：
#   - 没有模型凭证时**不无限重启**，打印 SKIP 后以 0 退出，由 systemd 不重启；
#   - 每次任务都用固定 session id，便于 dsh 自己压缩上下文；
#   - 所有输出同时进 journal 与 /var/lib/ai-host/dsh/last-run.log。
set -uo pipefail

DSH="${DSH:-/opt/dsh/node_modules/.bin/dsh}"
STATE="${DSH_STATE:-/var/lib/ai-host/dsh}"
QUEUE="$STATE/queue"
RESULTS="$STATE/results"
LOG="$STATE/last-run.log"
SESSION="ai-host-daemon"

mkdir -p "$QUEUE" "$RESULTS" "$STATE"

log() { printf '[%s] %s\n' "$(date -Is)" "$*"; }

# 凭证：优先环境变量（systemd EnvironmentFile / systemd-creds），其次文件
if [ -z "${DEEPSEEK_API_KEY:-}" ] && [ -r "$STATE/api_key" ]; then
  DEEPSEEK_API_KEY="$(cat "$STATE/api_key")"
  export DEEPSEEK_API_KEY
fi

if [ -z "${DEEPSEEK_API_KEY:-}" ]; then
  log "SKIP: 没有 DEEPSEEK_API_KEY（/var/lib/ai-host/dsh/api_key 或环境变量），dsh-daemon 不启动任务循环"
  # 注意：这里故意不调 dsh —— Node 启动会把 1.3GB 包读进 page cache，
  # 白白抬高空载 used（实测 +45MB）。版本自检放在 CI 探针里按需执行。
  exit 0
fi

export DSH_HOME="${DSH_HOME:-/var/lib/ai-host/dsh/home}"
export PATH="/opt/node/bin:$PATH"
mkdir -p "$DSH_HOME"

log "dsh-daemon 启动：$("$DSH" --version 2>&1)，队列 $QUEUE"

while :; do
  # 取最早的一个任务文件（*.json，内容按 /ai/tasks/new 契约）
  job="$(ls -1t "$QUEUE"/*.json 2>/dev/null | tail -1)"
  if [ -z "$job" ]; then sleep 5; continue; fi

  id="$(basename "$job" .json)"
  task="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("prompt",""))' "$job" 2>/dev/null || true)"
  if [ -z "$task" ]; then
    log "任务 $id 没有 prompt，丢弃"
    mv -f "$job" "$STATE/rejected-$id.json" 2>/dev/null || true
    continue
  fi

  log "执行任务 $id：${task:0:80}"
  out="$RESULTS/$id.json"
  (
    "$DSH" --profile headless --json --session-id "$SESSION" "$task"
  ) >"$out" 2>>"$LOG"
  rc=$?
  log "任务 $id 结束 rc=$rc，结果 $out"
  mv -f "$job" "$STATE/done-$id.json" 2>/dev/null || true
  sleep 2
done
