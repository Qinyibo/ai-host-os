#!/bin/bash
# dsh-daemon supervisor（4GB 机型默认模式：常驻 supervisor + 每任务 fork 一次 dsh）
#
# 为什么不是常驻 dsh：实测 dsh headless 峰值 RSS ~328MB，常驻会直接吃掉 4GB 机的内存预算。
# supervisor 自己只有 ~2MB，任务结束 dsh 就退出，内存全部归还。
#
# 队列/结果：/var/lib/ai-host/dsh/{queue,results}；每个任务一个 JSON（契约同 /ai/tasks/new）。
# 环境：/etc/ai-host/dsh.env 可提供 DEEPSEEK_API_KEY / DEEPSEEK_BASE_URL。
set -uo pipefail

DSH="${DSH:-/opt/dsh/node_modules/.bin/dsh}"
STATE="${DSH_STATE:-/var/lib/ai-host/dsh}"
QUEUE="$STATE/queue"
RESULTS="$STATE/results"
LOG="$STATE/last-run.log"
SESSION="ai-host-daemon"
POLL="${DSH_POLL_SECS:-2}"

mkdir -p "$QUEUE" "$RESULTS" "$STATE"

log() { printf '[%s] %s\n' "$(date -Is)" "$*" | tee -a "$LOG"; }

[ -f /etc/ai-host/dsh.env ] && . /etc/ai-host/dsh.env
if [ -z "${DEEPSEEK_API_KEY:-}" ] && [ -r "$STATE/api_key" ]; then
  DEEPSEEK_API_KEY="$(cat "$STATE/api_key")"; export DEEPSEEK_API_KEY
fi

if [ -z "${DEEPSEEK_API_KEY:-}" ]; then
  log "SKIP: 没有 DEEPSEEK_API_KEY（/etc/ai-host/dsh.env 或 /var/lib/ai-host/dsh/api_key）"
  exit 0
fi

export PATH="/opt/node/bin:$PATH"
export DSH_HOME="${DSH_HOME:-/var/lib/ai-host/dsh/home}"
mkdir -p "$DSH_HOME"
log "supervisor 启动 pid=$$ dsh=$("$DSH" --version 2>&1) queue=$QUEUE"

child_pid=""
trap '[ -n "$child_pid" ] && kill "$child_pid" 2>/dev/null; exit 0' TERM INT

while :; do
  job="$(ls -1tr "$QUEUE"/*.json 2>/dev/null | head -1)"
  if [ -z "$job" ]; then sleep "$POLL"; continue; fi

  id="$(basename "$job" .json)"
  # 用 node 解析：guest 里没有 python3，只有 node
  task="$(/opt/node/bin/node -e 'const fs=require("fs");try{const j=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));process.stdout.write(j.prompt||"")}catch(e){}' "$job" 2>/dev/null || true)"
  if [ -z "$task" ]; then
    log "任务 $id 无 prompt，丢弃"
    mv -f "$job" "$STATE/rejected-$id.json" 2>/dev/null || true
    continue
  fi

  out="$RESULTS/$id.json"; err="$RESULTS/$id.err"
  start=$(date +%s.%N)
  log "任务 $id 开始：${task:0:60}"

  # 关键：每个任务单独 fork，任务结束进程消失
  "$DSH" --profile headless --json --session-id "$SESSION" "$task" >"$out" 2>"$err" &
  child_pid=$!
  peak=0
  while kill -0 "$child_pid" 2>/dev/null; do
    if [ -r "/proc/$child_pid/status" ]; then
      rss=$(awk '/^VmRSS:/{printf "%d", $2/1024}' "/proc/$child_pid/status" 2>/dev/null || echo 0)
      [ "${rss:-0}" -gt "$peak" ] && peak=$rss
    fi
    sleep 0.2
  done
  wait "$child_pid"; rc=$?
  child_pid=""

  # 首次运行时 session 还不存在：去掉 --session-id 重跑一次
  if [ "$rc" != "0" ] && grep -q 'does not exist' "$err" 2>/dev/null; then
    log "session $SESSION 不存在，改为新建 session 重试"
    "$DSH" --profile headless --json "$task" >"$out" 2>"$err" &
    child_pid=$!
    while kill -0 "$child_pid" 2>/dev/null; do
      if [ -r "/proc/$child_pid/status" ]; then
        rss=$(awk '/^VmRSS:/{printf "%d", $2/1024}' "/proc/$child_pid/status" 2>/dev/null || echo 0)
        [ "${rss:-0}" -gt "$peak" ] && peak=$rss
      fi
      sleep 0.2
    done
    wait "$child_pid"; rc=$?
    child_pid=""
  fi
  end=$(date +%s.%N)

  dur=$(awk -v a="$start" -v b="$end" 'BEGIN{printf "%.1f", b-a}')
  log "任务 $id 结束 rc=$rc 耗时=${dur}s 峰值RSS=${peak}MB"
  {
    echo "{"
    echo "  \"task_id\": \"$id\", \"rc\": $rc, \"duration_s\": $dur,"
    echo "  \"peak_rss_mb\": $peak, \"result\": \"results/$id.json\""
    echo "}"
  } >"$RESULTS/$id.meta.json"
  mv -f "$job" "$STATE/done-$id.json" 2>/dev/null || true
done
