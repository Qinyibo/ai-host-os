#!/bin/bash
# dsh-daemon —— Scale-to-Zero 单实例 supervisor
#
# 行为（D7 修订）：
#   - supervisor 常驻（~3MB），空闲时不持有 dsh
#   - 任务到达才拉起一个 dsh（冷启 ~3s），同一时刻只允许一个（flock + pidfile 双保险）
#   - 队列有界（默认 32），溢出拒绝并写审计
#   - 全部空闲 N 秒（默认 300，env DSH_IDLE_SECS 覆盖）后 SIGTERM 释放
#   - dsh 崩溃：重试一次（重新入队），第二次失败标记 failed + 审计
set -uo pipefail

DSH="${DSH:-/opt/dsh/node_modules/.bin/dsh}"
STATE="${DSH_STATE:-/var/lib/ai-host/dsh}"
QUEUE="$STATE/queue"
RESULTS="$STATE/results"
AUDIT="$STATE/audit/events.jsonl"
LOCK="$STATE/dsh.lock"
PIDFILE="$STATE/dsh.pid"
IDLE_SECS="${DSH_IDLE_SECS:-300}"
MAX_QUEUE="${DSH_MAX_QUEUE:-32}"
SESSION="ai-host-daemon"

mkdir -p "$QUEUE" "$RESULTS" "$(dirname "$AUDIT")" "$STATE/home"

log() { printf '[%s] %s\n' "$(date -Is)" "$*"; }
audit() { printf '{"ts":%s,"actor":"dsh-daemon","action":"%s","detail":"%s"}\n' \
  "$(date +%s)" "$1" "${2//\"/\'}" >>"$AUDIT"; }

[ -f /etc/ai-host/dsh.env ] && . /etc/ai-host/dsh.env
if [ -z "${DEEPSEEK_API_KEY:-}" ] && [ -r "$STATE/api_key" ]; then
  DEEPSEEK_API_KEY="$(cat "$STATE/api_key")"; export DEEPSEEK_API_KEY
fi
if [ -z "${DEEPSEEK_API_KEY:-}" ]; then
  log "SKIP: 没有 DEEPSEEK_API_KEY"
  exit 0
fi

exec 9>"$LOCK"
if ! flock -n 9; then
  log "已有一个 dsh worker 持有锁，本进程退出"
  exit 0
fi
echo $$ >"$PIDFILE"
export PATH="/opt/node/bin:$PATH"
export DSH_HOME="${DSH_HOME:-$STATE/home}"

last_busy=$(date +%s)
child=""
cleanup() {
  [ -n "$child" ] && kill "$child" 2>/dev/null
  rm -f "$PIDFILE"
}
trap cleanup TERM INT

log "supervisor 启动 pid=$$ idle=${IDLE_SECS}s"

while :; do
  job="$(ls -1tr "$QUEUE"/*.json 2>/dev/null | head -1)"

  if [ -z "$job" ]; then
    now=$(date +%s)
    if [ $((now - last_busy)) -ge "$IDLE_SECS" ]; then
      log "空闲 ${IDLE_SECS}s，worker 退出并释放"
      audit "dsh.idle.exit" "idle ${IDLE_SECS}s"
      cleanup
      exit 0
    fi
    sleep 2
    continue
  fi

  count=$(ls -1 "$QUEUE"/*.json 2>/dev/null | wc -l)
  if [ "$count" -gt "$MAX_QUEUE" ]; then
    oldest="$(basename "$job" .json)"
    mv -f "$job" "$STATE/rejected-$oldest.json" 2>/dev/null || true
    log "队列超限（$count > $MAX_QUEUE），拒绝 $oldest"
    audit "dsh.queue.reject" "$oldest queue=$count"
    continue
  fi

  id="$(basename "$job" .json)"
  # 幂等：同一 task_id 已完成就不重复执行
  if [ -f "$RESULTS/$id.meta.json" ]; then
    mv -f "$job" "$STATE/done-$id.json" 2>/dev/null || true
    continue
  fi
  task="$(/opt/node/bin/node -e 'const fs=require("fs");try{const j=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));process.stdout.write(j.prompt||"")}catch(e){}' "$job" 2>/dev/null || true)"
  if [ -z "$task" ]; then
    mv -f "$job" "$STATE/rejected-$id.json" 2>/dev/null || true
    continue
  fi

  out="$RESULTS/$id.json"; err="$RESULTS/$id.err"
  start=$(date +%s.%N)
  "$DSH" --profile headless --json "$task" >"$out" 2>"$err" &
  child=$!
  peak=0
  while kill -0 "$child" 2>/dev/null; do
    rss=$(awk '/^VmRSS:/{printf "%d", $2/1024}' "/proc/$child/status" 2>/dev/null || echo 0)
    [ "${rss:-0}" -gt "$peak" ] && peak=$rss
    sleep 0.2
  done
  wait "$child"; rc=$?
  child=""
  end=$(date +%s.%N)
  dur=$(awk -v a="$start" -v b="$end" 'BEGIN{printf "%.1f", b-a}')

  if [ "$rc" != "0" ]; then
    if [ ! -f "$STATE/attempted-$id.json" ]; then
      : >"$STATE/attempted-$id.json"
      cp -f "$job" "$QUEUE/$id-retry.json" 2>/dev/null || true
      log "任务 $id 失败 rc=$rc，重试一次"
      audit "dsh.task.retry" "$id rc=$rc"
    else
      echo "{\"task_id\":\"$id\",\"rc\":$rc,\"failed\":true}" >"$RESULTS/$id.meta.json"
      log "任务 $id 二次失败，标记 failed"
      audit "dsh.task.failed" "$id rc=$rc"
    fi
  else
    {
      echo "{"
      echo "  \"task_id\": \"$id\", \"rc\": $rc, \"duration_s\": $dur,"
      echo "  \"peak_rss_mb\": $peak, \"result\": \"results/$id.json\""
      echo "}"
    } >"$RESULTS/$id.meta.json"
    log "任务 $id 完成 ${dur}s peak=${peak}MB"
  fi
  mv -f "$job" "$STATE/done-$id.json" 2>/dev/null || true
  last_busy=$(date +%s)
done
