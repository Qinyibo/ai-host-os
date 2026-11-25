#!/usr/bin/env bash
# soak.sh —— 长跑无人干预测试骨架（Phase 4 用；现在只留框架，不默认执行）
#
# 用法:
#   bash soak.sh --hours 12 [--round-min 30]
#
# 行为:
#   - 每 round-min 分钟跑一轮完整 ci.sh（含回滚 + scale-to-zero + 20 空间 spike）
#   - 记录每轮 exit code、used_cold_idle、OOM 次数、失败断言
#   - 全程无人工交互；任何一轮失败会记录并继续，最后汇总
set -uo pipefail
source "$(dirname "$0")/lib.sh"

HOURS=12
ROUND_MIN=30
while [ $# -gt 0 ]; do
  case "$1" in
    --hours) HOURS="$2"; shift ;;
    --round-min) ROUND_MIN="$2"; shift ;;
    *) die "未知参数: $1" ;;
  esac
  shift
done

OUT="$OUT_DIR/soak-$(new_run_id)"
mkdir -p "$OUT"
END=$(( $(date +%s) + HOURS * 3600 ))
ROUND=0
FAILED=0

log "soak 开始：${HOURS}h，每 ${ROUND_MIN}min 一轮，产物 $OUT"
while [ "$(date +%s)" -lt "$END" ]; do
  ROUND=$((ROUND + 1))
  R="$OUT/round-$ROUND"
  mkdir -p "$R"
  log "=== 第 $ROUND 轮 ==="
  if bash "$QCI/ci.sh" >"$R/ci.log" 2>&1; then
    ROUND_RC=0
  else
    ROUND_RC=$?
    FAILED=$((FAILED + 1))
  fi
  RUN_ID=$(ls -1dt "$OUT_DIR"/2026* 2>/dev/null | head -1 | xargs -r basename)
  USED=$(python3 -c "
import json,sys,glob,os
try:
    p='$OUT_DIR/$RUN_ID/metrics.json'
    m=json.load(open(p))
    print(m.get('used_cold_idle',''))
except Exception:
    print('')
" 2>/dev/null)
  OOM=$(journalctl --no-pager 2>/dev/null | grep -c 'Out of memory' || true)
  echo "{\"round\":$ROUND,\"rc\":$ROUND_RC,\"run_id\":\"$RUN_ID\",\"used_cold_idle\":$USED,\"oom_kernel_lines\":$OOM}" >>"$OUT/rounds.jsonl"
  log "第 $ROUND 轮 rc=$ROUND_RC used_cold_idle=${USED}MB"
  # 等到下一轮
  sleep "$((ROUND_MIN * 60))" || true
done

log "soak 结束：$ROUND 轮，失败 $FAILED 轮，汇总 $OUT/rounds.jsonl"
[ "$FAILED" -eq 0 ]
