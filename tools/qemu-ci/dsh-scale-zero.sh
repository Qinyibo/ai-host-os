#!/bin/bash
# Scale-to-Zero 验收：3 个「任务 → 空闲回收」循环，测内存与 dsh 单实例约束。
# 输出一行 JSON（进 metrics.json 的 dsh_scale_to_zero）。
# 判据：任务期 dsh 进程 ≤1；三循环无增长；空闲回收后相对冷启基线 ≤15MB（先排除 page cache）。
set -uo pipefail

IDLE="${DSH_IDLE_SECS:-10}"          # CI 里压缩到 10s，不真等 5 分钟
STATE=/var/lib/ai-host/dsh
BASELINE="${USED_COLD_IDLE:-}"       # collect 传入的冷启空载 used（唯一可比基线）
mkdir -p "$STATE/queue" "$STATE/results"

mem_used() { awk '/MemTotal/{t=$2}/MemAvailable/{a=$2}END{printf "%d", (t-a)/1024}' /proc/meminfo; }
dsh_count() {
  c=$(pgrep -fc 'dsh .*headless' 2>/dev/null | head -1)
  case "${c:-}" in ''|*[!0-9]*) echo 0 ;; *) echo "$c" ;; esac
}

# mock provider + 假 key，让任务真能跑完
mkdir -p /etc/ai-host
cat >/etc/ai-host/dsh.env <<'EOF'
DEEPSEEK_API_KEY=mock-not-a-real-key
DEEPSEEK_BASE_URL=http://127.0.0.1:8788
EOF
systemctl start mock-provider 2>/dev/null || true
sleep 1

idle_before=$(mem_used)
systemctl start dsh-daemon 2>/dev/null || true
systemctl restart dsh-daemon 2>/dev/null || true
sleep 2

cycles=()
max_conc=0
during=0
for i in 1 2 3; do
  cat >"$STATE/queue/cycle-$i.json" <<EOF
{"label":"CYCLE_$i","prompt":"读取 /ai/system/info 并报告内存 total_mb（cycle $i）"}
EOF
  for _ in $(seq 1 60); do
    c=$(dsh_count)
    [ "${c:-0}" -gt "$max_conc" ] && max_conc=$c
    m=$(mem_used); [ "$m" -gt "$during" ] && during=$m
    [ -f "$STATE/results/cycle-$i.meta.json" ] && break
    sleep 0.5
  done
  for _ in $(seq 1 $((IDLE + 30))); do
    s=$(systemctl is-active dsh-daemon 2>/dev/null || echo inactive)
    [ "$s" != "active" ] && break
    sleep 1
  done
  # 每个循环结束先 drop caches 再采 used：btrfs 元数据/page cache 会跨循环累积，
  # 不 drop 的话「3 循环无增长」量到的其实是缓存增长，不是泄漏（实测 btrfs 下 +17MB）。
  sync
  echo 3 >/proc/sys/vm/drop_caches 2>/dev/null || true
  sleep 1
  after=$(mem_used)
  cycles+=("{\"cycle\":$i,\"after_idle_mb\":$after,\"dsh_processes\":$c}")
done

# mock provider 常驻 ~40MB，会影响 after_idle 可比性：先停掉再测
systemctl stop mock-provider 2>/dev/null || true
sleep 1
after_idle=$(mem_used)

first=$(printf '%s' "${cycles[0]}" | sed -n 's/.*"after_idle_mb":\([0-9]*\).*/\1/p')
last=$(printf '%s' "${cycles[2]}" | sed -n 's/.*"after_idle_mb":\([0-9]*\).*/\1/p')
growth=$(( ${last:-0} - ${first:-0} ))

base=${BASELINE:-$idle_before}
delta=$(( after_idle - base ))

# 绝对值会被 page cache 漂移影响：超过 15MB 就 drop caches 复测一次，并以复测值为判据
delta_after_drop=""
eff_delta=$delta
if [ "$delta" -gt 15 ]; then
  sync
  echo 3 >/proc/sys/vm/drop_caches 2>/dev/null || true
  sleep 1
  after_drop=$(mem_used)
  delta_after_drop=$(( after_drop - base ))
  eff_delta=$delta_after_drop
fi

ok_flag=false
if [ "$max_conc" -le 1 ] && [ "$growth" -le 10 ] && [ "$eff_delta" -le 15 ]; then
  ok_flag=true
fi

printf '{"baseline_mb":%d,"idle_before_mb":%d,"during_tasks_mb":%d,"after_idle_mb":%d,"delta_vs_cold_mb":%d,"delta_after_dropcache_mb":%s,"effective_delta_mb":%d,"dsh_processes_during_tasks":%d,"idle_secs":%d,"cycles":[%s],"growth_mb":%d,"ok":%s}\n' \
  "$base" "$idle_before" "$during" "$after_idle" "$delta" "${delta_after_drop:-null}" "$eff_delta" "$max_conc" "$IDLE" \
  "$(IFS=,; echo "${cycles[*]}")" "$growth" "$ok_flag"
