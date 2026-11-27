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
WITH_ROLLBACK=1
WITH_DISTRIBUTION=0
DIST_N=7
ONLY=all
while [ $# -gt 0 ]; do
  case "$1" in
    --skip-build) SKIP_BUILD=1 ;;
    --mem) MEM_MB="$2"; shift ;;
    --with-rollback) WITH_ROLLBACK=1 ;;
    --with-distribution) WITH_DISTRIBUTION=1 ;;
    --dist-n) DIST_N="$2"; shift ;;
    --only) ONLY="$2"; shift ;;
    --only=*) ONLY="${1#--only=}" ;;
    *) die "未知参数: $1" ;;
  esac
  shift
done

ensure_dirs
RUN_ID="${RUN_ID:-$(new_run_id)}"
OUTDIR="$OUT_DIR/$RUN_ID"
mkdir -p "$OUTDIR"

log "==== QEMU-CI run $RUN_ID (mem=${MEM_MB}MB) ===="

# 0) 无人值守：全链路脚本不得出现交互式等待
UNATTENDED="$(bash "$QCI/check-unattended.sh" 2>/dev/null || echo '{"ok":false}')"
echo "unattended=$UNATTENDED"
case "$UNATTENDED" in
  *'"ok":true'*) : ;;
  *) die "检测到交互式等待：$UNATTENDED" ;;
esac

# 1) 契约
log "[1/5] 校验 /ai/* 契约（正例 + 反例）"
python3 "$REPO/schemas/validate.py" --selftest >"$OUTDIR/contracts.txt" 2>&1 || {
  cat "$OUTDIR/contracts.txt" >&2; die "契约校验失败"; }
python3 "$REPO/schemas/validate.py" --negative >>"$OUTDIR/contracts.txt" 2>&1 || {
  cat "$OUTDIR/contracts.txt" >&2; die "契约反例校验失败"; }
grep -E '合计|反例合计' "$OUTDIR/contracts.txt" || true

# 2) 镜像
# 只跑 rollback / distribution 时不需要重建镜像，也不需要主 run
if [ "$ONLY" = "rollback" ] || [ "$ONLY" = "distribution" ]; then
  log "--only $ONLY：跳过构建与主 run，复用现有镜像"
  SKIP_BUILD=1
  SKIP_MAIN=1
else
  SKIP_MAIN=0
fi
# skip main run
if [ "$SKIP_BUILD" = "1" ]; then
  log "[2/5] 跳过镜像构建（--skip-build）"
  [ -f "$DISK_IMG" ] || die "没有可用镜像: $DISK_IMG"
else
  if [ "$ONLY" = "contracts" ]; then
  log "--only contracts：契约校验完成，跳过构建/主 run/回滚/分布"
  exit 0
fi

log "[2/5] 构建镜像"
  bash "$QCI/build-image.sh" >"$OUTDIR/build.txt" 2>&1 || { tail -30 "$OUTDIR/build.txt" >&2; die "镜像构建失败"; }
  tail -1 "$OUTDIR/build.txt"
fi

# 3) 启动 + 采集（--only rollback/distribution 时跳过主 run）
STAGE_MAIN=1
case "$ONLY" in
  rollback|distribution) STAGE_MAIN=0 ;;
esac
if [ "$STAGE_MAIN" = "1" ]; then
  log "[3/5] QEMU 启动与采集"
  set +e
  bash "$QCI/run-qemu.sh" "$OUTDIR" "$MEM_MB"
  BOOT_RC=$?
  set -e
  [ "$BOOT_RC" = "0" ] || log "启动/采集返回 $BOOT_RC（继续尝试解析已有日志）"
fi

# 3b) 可选：GRUB 回滚演练（独立镜像，不影响本次 CI 启动）
if [ "$WITH_ROLLBACK" = "1" ] && { [ "$ONLY" = "all" ] || [ "$ONLY" = "rollback" ]; }; then
  log "[3b/5] GRUB 回滚演练（坏槽回滚 + 成功路径不回退）"
  set +e
  bash "$QCI/rollback-drill.sh" "$OUTDIR/rollback" >"$OUTDIR/rollback-drill.txt" 2>&1
  RB_RC=$?
  set -e
  if [ -f "$OUTDIR/rollback/rollback.json" ]; then
    cp -f "$OUTDIR/rollback/rollback.json" "$OUTDIR/rollback.json"
  fi
  echo "rollback_drill_rc=$RB_RC" | tee -a "$OUTDIR/rollback-drill.txt"
fi

# 3c) 可选：冷启内存分布（默认 7 次），门槛 p50<=295 / p95<=305（D17，btrfs 数据卷后）
if [ "$WITH_DISTRIBUTION" = "1" ] && { [ "$ONLY" = "all" ] || [ "$ONLY" = "distribution" ]; }; then
  log "[3c/5] 冷启内存分布（$DIST_N 次）"
  set +e
  bash "$QCI/mem-distribution.sh" "$DIST_N" "$OUTDIR/memdist" >"$OUTDIR/memdist.txt" 2>&1
  DIST_RC=$?
  set -e
  [ -f "$OUTDIR/memdist/distribution.json" ] && cp -f "$OUTDIR/memdist/distribution.json" "$OUTDIR/distribution.json"
  echo "mem_distribution_rc=$DIST_RC" | tee -a "$OUTDIR/memdist.txt"
fi

if [ "$STAGE_MAIN" = "0" ]; then
  log "--only $ONLY：完成，退出（未跑主 run，故不解析主指标）"
  exit 0
fi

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

# 结构化断言：全部读 metrics.json（以及同目录 distribution.json / rollback.json），不 grep 日志
assert_json() { # $1=python 表达式（可用 m / m_dist / m_rb）  $2=说明
  local expr="$1" desc="$2"
  local out
  out=$(python3 -c "
import json,sys,os
path=sys.argv[1]
m=json.load(open(path))
base=os.path.dirname(path)
def load(name):
    p=os.path.join(base,name)
    return json.load(open(p)) if os.path.exists(p) else {}
m_dist=load('distribution.json')
m_rb=load('rollback.json')
if m_rb and 'rollback' not in m:
    m['rollback']=m_rb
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
assert_json "m['btrfs']['ok'] is True" "btrfs 数据卷挂载 + @state/@work/@artifacts 三子卷"
assert_json "m['btrfs']['metadata_ratio'] == 1.0" "btrfs 元数据 single 剖面（-m single）"
assert_json "m.get('snapshot_total',0) <= 5 and m.get('snapshot_prune_audit',0) >= 1" "快照保留策略：打 6 个只剩 ≤5 且有 prune 审计"

# 冷启空载（唯一进 KPI）：只断言 used_cold_idle
# used_cold_idle 与分布是两次不同采样（主 run 的探针在采样前已经起来），不可比：
# 有 distribution.json 时以分布为准，不再拿主 run 的单点数字判。
if [ ! -f "$OUTDIR/distribution.json" ]; then
  assert_json "m.get('used_cold_idle') is not None and m['used_cold_idle'] <= 295" "冷启空载 used_cold_idle ≤ 295MB（无分布时的兜底，D17 门槛）"
fi

# Scale-to-Zero：相对冷启基线 ≤15MB、单实例、3 循环无泄漏
if python3 -c "import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get('dsh_scale_to_zero') else 1)" "$OUTDIR/metrics.json" 2>/dev/null; then
  assert_json "m['dsh_scale_to_zero']['dsh_processes_during_tasks'] <= 1" "Scale-to-Zero：任务期间 dsh 进程 ≤1"
  assert_json "(m['dsh_scale_to_zero'].get('delta_after_dropcache_mb') if m['dsh_scale_to_zero'].get('delta_after_dropcache_mb') is not None else m['dsh_scale_to_zero']['delta_vs_cold_mb']) <= 15" "Scale-to-Zero：空闲回收后相对冷启基线 ≤15MB（已排除 page cache）"
  assert_json "m['dsh_scale_to_zero']['growth_mb'] <= 10" "Scale-to-Zero：3 循环无增长"
fi

# 出网前置检查：不通就 fail，不许静默产出 chrome-error 样本。
# 若宿主跑着本地代理导致 guest DNS 被 fake-ip 污染，只要 TCP 443 通且 DoH 兜底可用，也算出网可用。
assert_json "m.get('egress', {}).get('egress_ok') is True or (m.get('egress', {}).get('dns_poisoned_by_local_proxy') is True and m.get('egress', {}).get('tcp_1_1_1_1_443') == 'ok')" "guest 出网（直连成功，或识别到代理 fake-ip 并由 DoH 兜底）"
# 浏览器 spike：只有真实样本才允许进入结论
if [ -f "$OUTDIR/metrics.json" ] && python3 -c "import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get('browser_spike') else 1)" "$OUTDIR/metrics.json"; then
  assert_json "m['browser_spike']['valid'] is True" "browser_spike 样本有效（真实 http 页面且 resources>0）"
  assert_json "m['browser_spike']['contexts'] >= 20" "browser_spike 建满 20 个 context"
fi

# /ai/browser 最小闭环：pool → new_space → evict → 再开
if python3 -c "import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get('browser_chain') else 1)" "$OUTDIR/metrics.json" 2>/dev/null; then
  assert_json "m.get('chrome_no_sandbox_flag') == 0" "Chromium 未使用 --no-sandbox（安全红线）"
  assert_json "int(m.get('oom_ai_fused') or 0) < 0" "ai-fused oom_score_adj 为负（AI 不被 OOM 先杀）"
  assert_json "(m.get('oom_chrome') in ('na', None)) or int(m.get('oom_chrome')) > 0" "Chromium oom_score_adj 为正（网页先被牺牲）"
  assert_json "m.get('chrome_runs_as') in ('ai-shell,', '')" "Chromium 以非 root 的 ai-shell 运行"
  assert_json "m.get('browser_chain']['ok'] is True" "/ai/browser 闭环（读 pool → 开空间 → 驱逐 → 再开）"
  assert_json "m['browser_chain']['meta_after_evict']['state'] == 'evicted'" "驱逐后 meta.state=evicted"
  assert_json "m['browser_chain']['pool_after_reopen']['active_spaces'] >= 1" "再开后池里有活跃空间"
  assert_json "m['browser_chain']['cookie_persisted'] is True" "驱逐→恢复后 cookie 仍在（不丢登录态）"
  assert_json "m['browser_chain']['evict_2']['ok'] is True" "重复驱逐幂等（不报错）"
  assert_json "m['browser_chain']['crash_recovered'] is True" "kill -9 后 systemd 拉起并恢复服务"
  assert_json "m['browser_chain']['idempotent_same_id'] is True" "同一 request_id 重复投递不重复建空间"
  assert_json "bool(m['browser_chain'].get('new_space_after_crash', {}).get('space_id'))" "崩溃恢复后仍能开空间"
fi

# 引导状态（GRUB + grubenv）
assert_json "m.get('boot_slot') in ('A','B')" "guest 报告了引导槽（boot_slot）"
assert_json "'boot_success' in m.get('grubenv_vars', {})" "grubenv 被正确读出"

# 回滚演练（可选）：读 rollback.json，不 grep 日志
if [ -f "$OUTDIR/rollback.json" ]; then
  assert_json "m['rollback']['fell_back'] is True" "坏槽演练：第 3 次回落到好槽"
  assert_json "m['rollback']['drill_boots'] <= 3" "坏槽演练：总启动次数 ≤3"
  assert_json "m['rollback']['boot_success'] == '1' and m['rollback']['boot_counter'] == '-1'" "回滚后 grubenv 标记成功"
  assert_json "m['rollback']['success_path']['slot'] == 'B' and m['rollback']['success_path']['boot_success'] == '1'" "成功路径停在 B 且不误回滚"
fi

# 内存分布（可选）：p50<=295、p95<=305（D17：btrfs 数据卷把冷启 p50 顶到 286，RFC 280 典型值守不住，已按决议上调）
if [ -f "$OUTDIR/distribution.json" ]; then
  assert_json "m_dist['p50'] <= 295" "冷启 p50 ≤ 295MB（btrfs 数据卷后新门槛，见 D17）"
  assert_json "m_dist['p95'] <= 305" "冷启 p95 ≤ 305MB（btrfs 数据卷后新门槛，见 D17）"
fi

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
