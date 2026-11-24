#!/usr/bin/env bash
# QEMU-CI 总入口：
#   契约校验 → 构建镜像 → 4GB QEMU 启动 → 抓指标/日志/截屏 → 解析 → 校验 guest 内 /ai 输出
#
# 用法:
#   bash ci.sh                 # 完整跑一次
#   bash ci.sh --skip-build    # 复用已有镜像
#   bash ci.sh --mem 8192      # 换内存
set -euo pipefail
source "$(dirname "$0")/lib.sh"

SKIP_BUILD=0
MEM_MB=4096
while [ $# -gt 0 ]; do
  case "$1" in
    --skip-build) SKIP_BUILD=1 ;;
    --mem) MEM_MB="$2"; shift ;;
    *) die "未知参数: $1" ;;
  esac
  shift
done

ensure_dirs
RUN_ID="${RUN_ID:-$(new_run_id)}"
OUTDIR="$OUT_DIR/$RUN_ID"
mkdir -p "$OUTDIR"

log "==== QEMU-CI run $RUN_ID (mem=${MEM_MB}MB) ===="

# 1) 契约
log "[1/5] 校验 /ai/* 契约（正例 + 反例）"
python3 "$REPO/schemas/validate.py" --selftest >"$OUTDIR/contracts.txt" 2>&1 || {
  cat "$OUTDIR/contracts.txt" >&2; die "契约校验失败"; }
python3 "$REPO/schemas/validate.py" --negative >>"$OUTDIR/contracts.txt" 2>&1 || {
  cat "$OUTDIR/contracts.txt" >&2; die "契约反例校验失败"; }
grep -E '合计|反例合计' "$OUTDIR/contracts.txt" || true

# 2) 镜像
if [ "$SKIP_BUILD" = "1" ]; then
  log "[2/5] 跳过镜像构建（--skip-build）"
  [ -f "$DISK_IMG" ] || die "没有可用镜像: $DISK_IMG"
else
  log "[2/5] 构建镜像"
  bash "$QCI/build-image.sh" >"$OUTDIR/build.txt" 2>&1 || { tail -30 "$OUTDIR/build.txt" >&2; die "镜像构建失败"; }
  tail -1 "$OUTDIR/build.txt"
fi

# 3) 启动 + 采集
log "[3/5] QEMU 启动与采集"
set +e
bash "$QCI/run-qemu.sh" "$OUTDIR" "$MEM_MB"
BOOT_RC=$?
set -e
[ "$BOOT_RC" = "0" ] || log "启动/采集返回 $BOOT_RC（继续尝试解析已有日志）"

# 4) 解析
log "[4/5] 解析指标"
python3 "$QCI/parse-report.py" "$OUTDIR" | tee "$OUTDIR/parse.json"

# 5) 校验 guest 内 ai-fused 的真实输出
log "[5/5] 校验 guest 内 /ai 输出"
CHECK="$OUTDIR/schema-check.txt"
: >"$CHECK"
AI_OK=1
while IFS=':' read -r vpath fname; do
  [ -n "$vpath" ] || continue
  if [ ! -f "$OUTDIR/$fname" ]; then
    echo "FAIL  $vpath  （guest 没有产出 $fname）" | tee -a "$CHECK"
    AI_OK=0
    continue
  fi
  if python3 "$REPO/schemas/validate.py" --path "$vpath" --file "$OUTDIR/$fname" >>"$CHECK" 2>&1; then
    echo "PASS  $vpath  （来自 guest 内 /ai）" | tee -a "$CHECK"
  else
    echo "FAIL  $vpath" | tee -a "$CHECK"
    AI_OK=0
  fi
done <<EOF
/ai/system/info:ai-system-info.json
/ai/tasks/summary:ai-tasks-summary.json
EOF

# 只读路径写入必须被拒（EROFS/EPERM），否则说明 FUSE 的写闸门没生效
WRITE_GUARD=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get('write_denied','MISSING'))" "$OUTDIR/metrics.json" 2>/dev/null || echo MISSING)
if [ "$WRITE_GUARD" = "PASS" ]; then
  echo "PASS  只读路径写入被拒绝（/ai/system/info → EROFS）" | tee -a "$CHECK"
else
  echo "FAIL  只读路径写入竟然成功（write_denied=$WRITE_GUARD）" | tee -a "$CHECK"
  AI_OK=0
fi

# 结构化断言：全部读 metrics.json，不 grep 日志
assert_json() { # $1=python 表达式（m 是 metrics dict）  $2=说明
  local expr="$1" desc="$2"
  local out
  out=$(python3 -c "
import json,sys
m=json.load(open(sys.argv[1]))
print('PASS' if ($expr) else 'FAIL')
" "$OUTDIR/metrics.json" 2>/dev/null || echo FAIL)
  echo "$out  $desc" | tee -a "$CHECK"
  [ "$out" = "PASS" ] || AI_OK=0
}

assert_json "m['mock_provider']['requests_count'] >= 2" "mock_provider 至少收到 2 次请求（tool_use + 收尾）"
assert_json "m['mock_provider']['last_tool'] == 'read'" "mock_provider 最后一次调用的是 read 工具"
assert_json "m['dsh_tasks']['done'] == m['dsh_tasks']['total'] == 3" "dsh 任务 3/3 完成"
assert_json "m['dsh_tasks']['rc_all_zero'] is True" "dsh 任务全部 rc=0"
assert_json "m['dsh_tasks']['peak_rss_mb'] < 600" "dsh 单任务峰值 RSS < 600MB"
assert_json "m['dsh_supervisor']['rss_mb'] <= 10 and m['dsh_supervisor']['rss_after_mb'] <= 10" "supervisor 常驻 ≤10MB 且不涨"
assert_json "m['ai_fused']['mount_present'] is True" "ai-fused 挂载点存在"

# 内存红线（p50/p95 由 5 次冷启分布提供，单次值只做参考）
assert_json "m['kpi']['idle_ram_le_280mb']['pass'] is True" "单次空载 used ≤ 280MB"

# 内存红线
TOTAL_PSS=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get('total_pss_mb','MISSING'))" "$OUTDIR/metrics.json" 2>/dev/null || echo MISSING)
echo "INFO  全系统 PSS 和 = ${TOTAL_PSS} MB（红线 280MB）" | tee -a "$CHECK"

# 把结论写进报告
{
  echo ""
  echo "## guest 内 /ai 输出的 schema 校验"
  echo ""
  echo '```'
  cat "$CHECK"
  echo '```'
} >>"$OUTDIR/summary.md"

log "产物目录: $OUTDIR"
echo
cat "$OUTDIR/summary.md" 2>/dev/null || true

[ "$BOOT_RC" = "0" ] || exit "$BOOT_RC"
[ "$AI_OK" = "1" ] || { log "guest 内 /ai 输出未通过 schema 校验"; exit 1; }
