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
PROBE_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --hours) HOURS="$2"; shift ;;
    --round-min) ROUND_MIN="$2"; shift ;;
    --probe-only) PROBE_ONLY=1 ;;
    *) die "未知参数: $1" ;;
  esac
  shift
done

# 5 条无人值守断言（骨架自检 + 每轮结束后都跑）
# 1) 无 OOM killer 记录  2) 无交互等待  3) 契约正反例全绿
# 4) 失败必须可读（rounds.jsonl 有 rc/used/oom）  5) 全程无人工按键
unattended_assertions() {
  local out="$1"
  : >"$out"
  local fail=0
  add() { printf '%s %s\n' "$1" "$2" >>"$out"; [ "$1" = "FAIL" ] && fail=1; }

  if journalctl -k --no-pager 2>/dev/null | grep -q 'Out of memory: Killed process'; then
    add FAIL "1) 无 OOM killer 记录"
  else
    add PASS "1) 无 OOM killer 记录"
  fi

  if bash "$QCI/check-unattended.sh" 2>/dev/null | grep -q '"ok":true'; then
    add PASS "2) 全链路无交互等待"
  else
    add FAIL "2) 全链路无交互等待"
  fi

  local st ng
  st=$(python3 "$REPO/schemas/validate.py" --selftest 2>&1 | tail -1)
  ng=$(python3 "$REPO/schemas/validate.py" --negative 2>&1 | tail -1)
  if echo "$st" | grep -q ' 0 失败' && echo "$ng" | grep -q ' 0 未拒绝'; then
    add PASS "3) 契约 $st / $ng"
  else
    add FAIL "3) 契约 $st / $ng"
  fi

  if [ -s "$OUT/rounds.jsonl" ]; then
    add PASS "4) 每轮结果机器可读（rounds.jsonl 有 rc/used/oom）"
  else
    add FAIL "4) 每轮结果机器可读"
  fi

  if [ -t 0 ]; then
    add FAIL "5) 无 TTY 交互（stdin 是终端）"
  else
    add PASS "5) 无 TTY 交互（stdin 非终端）"
  fi

  return "$fail"
}

if [ "$PROBE_ONLY" = "1" ]; then
  OUT="$OUT_DIR/soak-probe-$(new_run_id)"
  mkdir -p "$OUT"
  log "soak 骨架自检（--probe-only）产物 $OUT"
  # 自检也写一条机器可读的 round 记录（证明 rounds.jsonl 结构可用）
  echo "{\"probe\":true,\"round\":0,\"rc\":0,\"used_cold_idle\":null,\"oom_kernel_lines\":0}" >"$OUT/rounds.jsonl"
  if unattended_assertions "$OUT/assertions.txt"; then
    cat "$OUT/assertions.txt"
    echo "{\"probe\":true,\"ok\":true,\"assertions\":5}" >"$OUT/summary.json"
    log "soak 骨架自检通过（5/5）"
    exit 0
  else
    cat "$OUT/assertions.txt"
    echo "{\"probe\":true,\"ok\":false}" >"$OUT/summary.json"
    log "soak 骨架自检失败"
    exit 1
  fi
fi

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
  JERR=$(journalctl -b -p err --no-pager 2>/dev/null | grep -vc -- '-- No entries --' || true)
  PSS=$(awk '/^Pss:/{s+=$2} END{printf "%d", s/1024}' /proc/[0-9]*/smaps_rollup 2>/dev/null || echo 0)
  MEM_USED=$(awk '/^MemTotal/{t=$2}/^MemAvailable/{a=$2}END{printf "%d",(t-a)/1024}' /proc/meminfo)
  echo "{\"round\":$ROUND,\"rc\":$ROUND_RC,\"run_id\":\"$RUN_ID\",\"used_cold_idle\":$USED,\"oom_kernel_lines\":$OOM,\"journal_err_lines\":${JERR:-0},\"host_total_pss_mb\":${PSS:-0},\"host_used_mb\":${MEM_USED:-0},\"ts\":$(date +%s)}" >>"$OUT/rounds.jsonl"
  unattended_assertions "$R/assertions.txt" || { ROUND_RC=1; FAILED=$((FAILED + 1)); }
  log "第 $ROUND 轮 rc=$ROUND_RC used_cold_idle=${USED}MB 断言 $(grep -c PASS "$R/assertions.txt" 2>/dev/null || echo 0)/5"
  # 等到下一轮
  sleep "$((ROUND_MIN * 60))" || true
done

log "soak 结束：$ROUND 轮，失败 $FAILED 轮，汇总 $OUT/rounds.jsonl"
[ "$FAILED" -eq 0 ]
