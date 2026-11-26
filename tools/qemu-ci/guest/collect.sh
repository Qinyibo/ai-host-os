#!/bin/bash
# QEMU-CI 采集探针：在 guest 内抓开机耗时 / 内存 / journald 错误，
# 打到串口（console）与 /var/lib/ai-host/ci/report.txt，然后自动关机。
# 宿主用 ===AI_CI_*=== 标记切分串口日志。
set -uo pipefail

REPORT=/var/lib/ai-host/ci/report.txt
HOLD="${AI_CI_HOLD_SECS:-30}"
mkdir -p /var/lib/ai-host/ci

# host → guest 控制面（run-qemu.sh 可能在 MEMDIST=1 时挂一个 4KB 只读小盘）。
# 识别方式：/sys/block/vd* 里 size ≤ 64 扇区的那块；读第一扇区取一行 KEY=VALUE。
for _b in /sys/block/vd*; do
  [ -e "$_b/size" ] || continue
  _sz=$(cat "$_b/size" 2>/dev/null || echo 0)
  if [ "${_sz:-0}" -gt 0 ] && [ "${_sz:-0}" -le 64 ]; then
    _ctl=$(dd if="/dev/$(basename "$_b")" bs=512 count=1 2>/dev/null | tr -d '\000' | head -c 256)
    case "$_ctl" in *MEMDIST=1*) MEMDIST=1 ;; esac
    break
  fi
done
export MEMDIST="${MEMDIST:-0}"

exec > >(tee "$REPORT") 2>&1

# timer 已保证在开机事务之后触发；这里再兜底等 10s，确保 systemd-analyze 可用
for _ in $(seq 1 50); do
  st="$(systemctl is-system-running 2>/dev/null || true)"
  case "$st" in running|degraded) break;; esac
  sleep 0.2
done

# 固件耗时只有 efivarfs 可读时才拿得到；systemd 在某些镜像里不会自动挂
mountpoint -q /sys/firmware/efi/efivars 2>/dev/null || \
  mount -t efivarfs efivarfs /sys/firmware/efi/efivars 2>/dev/null || true

# 等 ai-fused 把 /ai 挂上（最多 10s），否则下面的 FUSE 读数没意义
for _ in $(seq 1 50); do [ -r /ai/system/info ] && break; sleep 0.2; done

# 空 slice 会被 systemd 自动回收；起两个临时 sleep 单元把 ai-ui / ai-browser 撑住，
# 这样 memory.max / memory.current 才有真实数据（不是业务实现，只是资源树自检）。
for s in ai-ui ai-browser; do
  systemd-run --slice="$s.slice" --unit="ai-ci-probe-${s//-/_}" --quiet --collect \
    /bin/sleep 25 >/dev/null 2>&1 || true
done
sleep 0.5

hr() { printf '%s\n' "------------------------------------------------------------"; }

echo "===AI_CI_REPORT_BEGIN==="
echo "collected_at=$(date -Is)"
echo "hostname=$(hostname)"
echo "uname=$(uname -r)"
echo "boot_id=$(cat /proc/sys/kernel/random/boot_id)"
echo "boot_slot=$(grep -o 'ai_slot=[AB]' /proc/cmdline 2>/dev/null | head -1 | cut -d= -f2)"
echo "grubenv=$(grub-editenv /boot/efi/boot/grub/grubenv list 2>/dev/null | tr '\n' ' ')"

# 空载基线要在任何探针（node / systemd-run）启动前抓，否则 KPI 会被自己的探针污染
hr; echo "## free -m (baseline, 空载)"
free -m 2>&1 || true

# 等 udev coldplug 收尾再采一次：开机 3s 时还有 7-8 个 udev-worker 在跑（每个 ~5MB），
# 那不是稳态，不能算进"空载"。等 worker 真正退出（最多 10s）再采样。
udevadm settle --timeout=15 2>/dev/null || true
for _ in $(seq 1 50); do
  n=$(pgrep -c 'udev-worker' 2>/dev/null || echo 0)
  [ "${n:-0}" = "0" ] && break
  sleep 0.2
done
sleep 1
# 稳态采样：等到开机 ≥25s，再连采 3 次取最小值。
# 原因：15s 时偶发还有后台任务（dsh 启动、udev 收尾），单次采样会在 267~290 之间跳，
# 导致 KPI 断言假阴性。取"稳定窗口内最小值"才是真实空载。
while [ "$(cut -d. -f1 /proc/uptime)" -lt 25 ]; do sleep 1; done
_m1=$(free -m | awk '/^Mem:/{print $3}'); sleep 2
_m2=$(free -m | awk '/^Mem:/{print $3}'); sleep 2
_m3=$(free -m | awk '/^Mem:/{print $3}')
USED_MIN=$(( _m1 < _m2 ? (_m1 < _m3 ? _m1 : _m3) : (_m2 < _m3 ? _m2 : _m3) ))
hr; echo "## free -m (idle, udev 已 settle)"
free -m 2>&1 || true
echo "used_idle_samples_mb=$_m1,$_m2,$_m3"
echo "used_idle_min_mb=$USED_MIN"
echo "udev_workers_at_idle=$(pgrep -c 'udev-worker' 2>/dev/null || echo 0)"
# 唯一可比的冷启空载基线：后面所有内存断言都以它为准
USED_COLD_IDLE=$USED_MIN
export USED_COLD_IDLE

# ---- MEMDIST=1：冷启分布最小模式 -------------------------------------------
# 冷启分布只关心 boot health / 空载 3 次采样 / module_count / noatime / grubenv。
# scale-zero 三循环、supervisor 演练、mock provider、browser chain、20 空间 spike、
# net probe 全部跳过 —— 那些是主 run 的活，混进来会让一轮 7 分钟、ready 必然超时。
if [ "$MEMDIST" = "1" ]; then
  hr; echo "## systemd-analyze"
  systemd-analyze 2>&1 || true
  hr; echo "## memdist minimal kit"
  echo "module_count=$(lsmod 2>/dev/null | tail -n +2 | wc -l)"
  echo "btrfs_mounted=$(mount -t btrfs 2>/dev/null | wc -l)"
  echo "btrfs_subvols=$(btrfs subvolume list /var/lib/ai-host 2>/dev/null | awk '{print $NF}' | sort | tr '\n' ',' | sed 's/,$//')"
  echo "btrfs_metadata_ratio=$(btrfs filesystem usage /var/lib/ai-host 2>/dev/null | awk -F: '/Metadata ratio/{gsub(/ /,"",$2);print $2}' | head -1)"
  echo "qgroup_mode=$(cat /var/lib/ai-host/.qgroup_mode 2>/dev/null || echo 1)"
  if mount | grep -Eq 'on / .*noatime'; then echo "root_noatime=yes"; else echo "root_noatime=no"; fi
  echo "grubenv=$(grub-editenv /boot/efi/boot/grub/grubenv list 2>/dev/null | tr '\n' ' ')"
  echo "boot_slot=$(grep -o 'ai_slot=[AB]' /proc/cmdline 2>/dev/null | head -1 | cut -d= -f2)"
  free -m 2>&1 || true
  echo "kpi_used_cold_idle_mb=$USED_COLD_IDLE"
  # 归属：空载基线里到底谁在吃内存（B2 起 ai-workspaced 常驻，必须能对账）
  hr; echo "## memdist attribution (top RSS)"
  for d in /proc/[0-9]*; do
    pid=${d#/proc/}
    [ -r "$d/status" ] || continue
    rss=$(awk '/^VmRSS:/{print $2}' "$d/status" 2>/dev/null)
    name=$(awk -F'\t' '/^Name:/{print $2}' "$d/status" 2>/dev/null)
    [ -n "${rss:-}" ] && echo "${rss:-0} $pid $name"
  done | sort -rn | head -8 | while read -r kb pid name; do
    echo "top_rss_kb=$kb pid=$pid name=$name"
  done
  for u in ai-fused ai-workspaced dsh-daemon systemd-journald systemd-udevd; do
    cur=$(systemctl show -p MemoryCurrent --value "$u" 2>/dev/null || echo 0)
    [ "$cur" = "[not set]" ] && cur=0
    echo "unit_mem_mb=$(( ${cur:-0} / 1024 / 1024 )) unit=$u"
  done
  echo "buff_cache_mb=$(awk '/^Cached:/{printf "%d", $2/1024}' /proc/meminfo)"
  echo "===AI_CI_REPORT_END==="
  echo "===AI_CI_READY==="
  sleep "$HOLD"
  sync
  echo "===AI_CI_POWEROFF==="
  systemctl poweroff --no-block 2>/dev/null || poweroff -f
  exit 0
fi

hr; echo "## systemd-analyze"
systemd-analyze 2>&1 || true

hr; echo "## systemd-analyze blame (top 10)"
systemd-analyze blame 2>&1 | head -10 || true

hr; echo "## firmware / efi"
echo "efi_dir=$(ls /sys/firmware/efi 2>/dev/null | tr '\n' ' ')"
echo "efivars_count=$(ls /sys/firmware/efi/efivars 2>/dev/null | wc -l)"
for v in LoaderTimeInitUSec LoaderTimeExecUSec LoaderInfo; do
  echo "$v=$(cat /sys/firmware/efi/efivars/$v-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f 2>/dev/null | tr -d '\0' | cut -c1-60)"
done

hr; echo "## free -m (after agent probe)"
free -m 2>&1 || true

hr; echo "## swaps (zram)"
cat /proc/swaps 2>&1 || true

hr; echo "## journald errors (this boot, priority<=err)"
journalctl -b -p err --no-pager -o short-iso 2>&1 | tail -50 || true
ERRN=$(journalctl -b -p err --no-pager 2>/dev/null | grep -v -- '-- No entries --' | grep -c . || true)
echo "journal_err_lines=${ERRN:-0}"

hr; echo "## failed units"
systemctl --failed --no-legend --no-pager 2>&1 || true

hr; echo "## cgroups v2 slices"
systemd-cgls --no-pager -l 2>&1 | head -40 || true

hr; echo "## memory cgroup limits"
echo "cgroup_type=$(stat -fc %T /sys/fs/cgroup 2>&1)"
echo "cgroup_controllers=$(cat /sys/fs/cgroup/cgroup.controllers 2>/dev/null || echo n/a)"
# ai-core.slice 会自动挂在父 slice ai.slice 下面，先试平层再试嵌套
cg_read() { # $1=slice $2=file
  local p="/sys/fs/cgroup/$1/$2"
  [ -e "$p" ] || p="/sys/fs/cgroup/ai.slice/$1/$2"
  cat "$p" 2>/dev/null || echo absent
}
for s in ai-core.slice ai-ui.slice ai-browser.slice; do
  printf '%-16s max=%-10s current=%s\n' "$s" "$(cg_read "$s" memory.max)" "$(cg_read "$s" memory.current)"
done

hr; echo "## block devices"
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS 2>&1 || true

hr; echo "## network"
ip -br addr 2>&1 || true

hr; echo "## /ai virtual tree (ai-fused 挂载后)"
ls -la /ai 2>&1 || true
echo "ai_fused_active=$(systemctl is-active ai-fused 2>&1)"
echo "fuse_dev=$(ls -l /dev/fuse 2>&1)"
mount | grep -E ' on /ai ' || echo "MOUNT_MISSING"
echo "--- journalctl -u ai-fused ---"
journalctl -u ai-fused -b --no-pager -o cat 2>&1 | tail -15 || true

hr; echo "## /ai system info (FUSE)"
cat /ai/system/info 2>&1 || true

hr; echo "## /ai tasks summary (FUSE)"
cat /ai/tasks/summary 2>&1 || true

hr; echo "## /ai write guard"
if ( echo probe-write > /ai/system/info ) 2>/tmp/ai_write.err; then
  echo "write_denied=FAIL"
else
  echo "write_denied=PASS"
  echo "write_denied_err=$(cat /tmp/ai_write.err 2>/dev/null)"
fi

hr; echo "## process memory (RSS/PSS)"
echo "smaps_rollup_readable=$([ -r /proc/self/smaps_rollup ] && echo yes || echo no)"
echo "smaps_readable=$([ -r /proc/self/smaps ] && echo yes || echo no)"
echo "awk_impl=$(awk -W version 2>&1 | head -1)"
# PSS：优先读 smaps_rollup 的 "Pss:" 行；取不到就退回逐映射的 smaps 求和。
# 注意：实测这个 6.8 内核的 smaps_rollup 首次 open/read 可能返回空，
# 所以失败时重读一次再退到 smaps；仍取不到就明确输出 n/a（不伪装成 0）。
pss_mb() {
  local p="$1" kb v
  for _ in 1 2; do
    kb=$(grep -m1 '^Pss:' "/proc/$p/smaps_rollup" 2>/dev/null | tr -cd '0-9\n' | head -c 8)
    [ -n "$kb" ] && { echo $(( kb / 1024 )); return; }
  done
  v=$(cat "/proc/$p/smaps" 2>/dev/null | grep '^Pss:' | tr -cd '0-9\n' \
      | awk '{s+=$1} END{if (s>0) printf "%d", s/1024; else printf "n/a"}')
  echo "${v:-n/a}"
}
rss_mb() { awk '/^VmRSS:/{printf "%d", $2/1024}' "/proc/$1/status" 2>/dev/null; }
for svc in ai-fused dsh-daemon ai-compositor ai-browserd; do
  pid=$(systemctl show -p MainPID --value "$svc" 2>/dev/null || echo 0)
  cur=$(systemctl show -p MemoryCurrent --value "$svc" 2>/dev/null || echo 0)
  [ "$cur" = "[not set]" ] && cur=0
  cg_mb=$(( ${cur:-0} / 1024 / 1024 ))
  if [ "${pid:-0}" != "0" ] && [ -d "/proc/$pid" ]; then
    echo "svc=$svc pid=$pid rss_mb=$(rss_mb "$pid") pss_mb=$(pss_mb "$pid") cgroup_mb=$cg_mb"
  else
    echo "svc=$svc pid=0 rss_mb=0 pss_mb=n/a cgroup_mb=0 state=not-running"
  fi
done
total_pss=0
for d in /proc/[0-9]*; do
  v=$(pss_mb "${d#/proc/}" 2>/dev/null)
  case "$v" in ''|*[!0-9]*) continue ;; esac
  total_pss=$((total_pss + v))
done
echo "total_pss_mb=$total_pss"
echo "proc_count=$(ls -d /proc/[0-9]* 2>/dev/null | wc -l)"

hr; echo "## dsh Scale-to-Zero（3 循环，CI 压缩 idle）"
if [ -x /opt/dsh/node_modules/.bin/dsh ]; then
  SZ="$(DSH_IDLE_SECS=10 USED_COLD_IDLE=$USED_COLD_IDLE bash /usr/local/lib/ai-host/dsh-scale-zero.sh 2>/tmp/scale-zero.err | tail -1)"
  echo "dsh_scale_to_zero=${SZ:-{\"ok\":false}}"
  echo "scale_zero_stderr=$(tail -3 /tmp/scale-zero.err 2>/dev/null | tr '\n' '|' | cut -c1-300)"
else
  echo "dsh 未安装，跳过"
fi

hr; echo "## meminfo breakdown"
for k in MemTotal MemFree MemAvailable Buffers Cached Slab SReclaimable SUnreclaim \
         PageTables KernelStack Shmem ZramUsed SwapTotal; do
  awk -v key="$k:" '$1==key{printf "%s_mb=%d\n", key, $2/1024}' /proc/meminfo
done

hr; echo "## memory audit (top RSS)"
# 找谁在吃内存：前 12 个进程的 RSS
for d in /proc/[0-9]*; do
  pid=${d#/proc/}
  [ -r "$d/status" ] || continue
  rss=$(awk '/^VmRSS:/{print $2}' "$d/status" 2>/dev/null)
  name=$(awk -F'\t' '/^Name:/{print $2}' "$d/status" 2>/dev/null)
  [ -n "${rss:-}" ] && echo "${rss:-0} $pid $name"
done | sort -rn | head -12 | while read -r kb pid name; do
  echo "rss_kb=$kb pid=$pid name=$name"
done

hr; echo "## slab top"
if command -v slabtop >/dev/null 2>&1; then
  slabtop -o -s c 2>/dev/null | head -8
else
  grep -E '^(Slab|SReclaimable|SUnreclaim)' /proc/meminfo
fi

hr; echo "## resident services (cgroup MemoryCurrent / RSS)"
for u in systemd-journald systemd-networkd systemd-resolved systemd-logind \
         systemd-udevd getty@tty1 ai-fused dsh-daemon; do
  pid=$(systemctl show -p MainPID --value "$u" 2>/dev/null || echo 0)
  cur=$(systemctl show -p MemoryCurrent --value "$u" 2>/dev/null || echo 0)
  [ "$cur" = "[not set]" ] && cur=0
  if [ "${pid:-0}" != "0" ] && [ -d "/proc/$pid" ]; then
    rss=$(awk '/^VmRSS:/{printf "%d", $2/1024}' "/proc/$pid/status" 2>/dev/null || echo 0)
    echo "unit=$u pid=$pid cgroup_mb=$(( ${cur:-0} / 1024 / 1024 )) rss_mb=$rss"
  else
    echo "unit=$u pid=0 state=not-running"
  fi
done
echo "getty_running=$(systemctl list-units 'getty@*' --no-legend --no-pager 2>/dev/null | grep -c 'getty@')"

hr; echo "## journald footprint"
echo "journal_disk_usage=$(journalctl --disk-usage 2>/dev/null | tail -1)"
journalctl --disk-usage 2>/dev/null | tail -1
for k in RuntimeMaxUse SystemMaxUse Storage; do
  echo "$k=$(journalctl -u systemd-journald --no-pager 2>/dev/null | grep -m1 -o "$k=[^ ]*" || echo n/a)"
done
echo "journald_memory_current_mb=$(awk '/^memory.current/{printf "%d", $1/1024/1024}' /sys/fs/cgroup/system.slice/systemd-journald.service/memory.current 2>/dev/null || echo 0)"
echo "journald_memory_max=$(cat /sys/fs/cgroup/system.slice/systemd-journald.service/memory.max 2>/dev/null || echo n/a)"

hr; echo "## df -h"

df -h 2>&1 | head -12

hr; echo "## lsmod"
lsmod 2>/dev/null | head -25 || true
echo "module_count=$(lsmod 2>/dev/null | tail -n +2 | wc -l)"
echo "btrfs_mounted=$(mount -t btrfs 2>/dev/null | wc -l)"
echo "btrfs_subvols=$(btrfs subvolume list /var/lib/ai-host 2>/dev/null | awk '{print $NF}' | sort | tr '\n' ',' | sed 's/,$//')"
echo "btrfs_metadata_ratio=$(btrfs filesystem usage /var/lib/ai-host 2>/dev/null | awk -F: '/Metadata ratio/{gsub(/ /,"",$2);print $2}' | head -1)"

hr; echo "## 快照保留策略（打 6 个应只剩 5，且出现 prune 审计）"
if [ -r /ai/fs/snapshot ]; then
  # 主 run 此前不建 /work/t900，这里自造一个（这本身也是 FUSE 写入路径的实测）
  mkdir -p /work/t900 2>/dev/null
  echo snap-probe > /work/t900/snap_probe.txt 2>/dev/null
  for _i in 1 2 3 4 5 6; do echo '{"task_id":"t900"}' > /ai/fs/snapshot 2>/dev/null; done
  _tot=$(/opt/node/bin/node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).total||0)}catch{console.log(-1)}})' < /ai/fs/snapshots 2>/dev/null)
  _exc=$(/opt/node/bin/node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);console.log(j.snapshots.reduce((a,b)=>a+(b.exclusive_kb||0),0))}catch{console.log(-1)}})' < /ai/fs/snapshots 2>/dev/null)
  echo "snapshot_total=${_tot:-1}"
  echo "snapshot_exclusive_kb_sum=${_exc:-0}"
  echo "snapshot_prune_audit=$(grep -c 'snapshot.pruned' /var/lib/ai-host/audit/events.jsonl 2>/dev/null || echo 0)"
  echo "snapshot_backend=$(cat /ai/fs/snapshots 2>/dev/null | grep -o '"backend":"[a-z]*"' | head -1)"
fi
echo "qgroup_mode=$(cat /var/lib/ai-host/.qgroup_mode 2>/dev/null || echo 1)"

DSH_BIN=/opt/dsh/node_modules/.bin/dsh
export PATH=/opt/node/bin:$PATH

hr; echo "## dsh + mock provider 闭环（不引入真 key）"
DSH_ENV_KEY="mock-not-a-real-key"
DSH_ENV_BASE="http://127.0.0.1:8788"
# mock provider 按需拉起：它常驻约 40MB，不能挂在开机里污染空载基线
systemctl start mock-provider 2>/dev/null || true
for _ in $(seq 1 20); do
  curl -sf -m 2 "$DSH_ENV_BASE/v1/messages" >/dev/null 2>&1 && break
  systemctl is-active -q mock-provider || break
  sleep 0.3
done
if [ -x "$DSH_BIN" ]; then
  echo "mock_provider_active=$(systemctl is-active mock-provider 2>&1)"
  echo "dsh_task_start=$(date +%s)"
  DEEPSEEK_API_KEY="$DSH_ENV_KEY" DEEPSEEK_BASE_URL="$DSH_ENV_BASE" \
  DSH_HOME=/var/lib/ai-host/dsh/home \
  timeout 180 "$DSH_BIN" --profile headless --json "读取 /ai/system/info 并报告内存 total_mb" \
    >/tmp/dsh-task.json 2>/tmp/dsh-task.err
  rc=$?
  echo "dsh_task_end=$(date +%s) rc=$rc"
  echo "dsh_task_has_total=$(
    grep -aoE 'total_mb[^0-9]{0,6}[0-9]+' /tmp/dsh-task.json 2>/dev/null | head -1
  )"
  echo "dsh_task_bytes=$(wc -c </tmp/dsh-task.json 2>/dev/null || echo 0)"
  echo "--- dsh 最后一条事件 ---"
  tail -1 /tmp/dsh-task.json 2>/dev/null | cut -c1-400
  echo "--- dsh stderr 末 3 行 ---"
  tail -3 /tmp/dsh-task.err 2>/dev/null
  echo "--- mock provider 请求记录 ---"
  tail -3 /var/lib/ai-host/mock-provider/requests.jsonl 2>/dev/null || echo "(没有请求)"
  systemctl stop mock-provider 2>/dev/null || true
else
  echo "dsh 未安装，跳过"
fi

hr; echo "## dsh-daemon supervisor 3 任务演练（按需 fork）"
if [ -x "$DSH_BIN" ]; then
  mkdir -p /etc/ai-host /var/lib/ai-host/dsh/queue /var/lib/ai-host/dsh/results
  cat >/etc/ai-host/dsh.env <<'ENVEOF'
DEEPSEEK_API_KEY=mock-not-a-real-key
DEEPSEEK_BASE_URL=http://127.0.0.1:8788
ENVEOF
  systemctl start mock-provider 2>/dev/null || true
  systemctl restart dsh-daemon 2>/dev/null || true
  sleep 2
  sup_pid=$(systemctl show -p MainPID --value dsh-daemon 2>/dev/null || echo 0)
  sup_rss=$(awk '/^VmRSS:/{printf "%d", $2/1024}' "/proc/${sup_pid:-0}/status" 2>/dev/null || echo 0)
  echo "supervisor_pid=${sup_pid:-0} supervisor_rss_mb=${sup_rss:-0}"
  free_before=$(awk '/MemAvailable/{printf "%d", $2/1024}' /proc/meminfo)

  for i in 1 2 3; do
    cat >"/var/lib/ai-host/dsh/queue/task-0$i.json" <<EOF
{"label":"MOCK_READ_$i","prompt":"读取 /ai/system/info 并报告内存 total_mb（第 $i 次）"}
EOF
  done

  for _ in $(seq 1 60); do
    n=$(ls -1 /var/lib/ai-host/dsh/results/task-0*.meta.json 2>/dev/null | wc -l)
    [ "$n" -ge 3 ] && break
    sleep 1
  done
  echo "tasks_done=$(ls -1 /var/lib/ai-host/dsh/results/task-0*.meta.json 2>/dev/null | wc -l)/3"
  for m in /var/lib/ai-host/dsh/results/task-0*.meta.json; do
    [ -f "$m" ] && echo "meta=$(tr -d '\n ' <"$m")"
  done
  echo "results_with_total=$(grep -l 'total_mb' /var/lib/ai-host/dsh/results/task-0*.json 2>/dev/null | wc -l)/3"
  echo "err_sample=$(tail -2 /var/lib/ai-host/dsh/results/task-01.err 2>/dev/null | tr '\n' '|' | cut -c1-300)"

  # ---- 结构化字段（ci.sh 直接读 metrics.json，不 grep 日志）----
  req_file=/var/lib/ai-host/mock-provider/requests.jsonl
  echo "mock_requests_count=$(grep -c . "$req_file" 2>/dev/null || echo 0)"
  echo "mock_last_tool=$(grep -o '"tool":"[^"]*"' "$req_file" 2>/dev/null | tail -1 | cut -d'"' -f4)"
  echo "mock_active=$(systemctl is-active mock-provider 2>&1)"
  echo "dsh_tasks_total=3"
  echo "dsh_tasks_done=$(ls -1 /var/lib/ai-host/dsh/results/task-0*.meta.json 2>/dev/null | wc -l)"
  echo "dsh_tasks_rc_all_zero=$(grep -h '"rc": 0' /var/lib/ai-host/dsh/results/task-0*.meta.json 2>/dev/null | wc -l)"
  echo "dsh_tasks_avg_sec=$(awk -F'"duration_s": ' '/duration_s/ {gsub(/,/,"",$2); s+=$2; n++} END{if(n>0) printf "%.1f", s/n; else print 0}' /var/lib/ai-host/dsh/results/task-0*.meta.json 2>/dev/null)"
  echo "dsh_tasks_peak_rss_mb=$(awk -F'"peak_rss_mb": ' '/peak_rss_mb/ {gsub(/,/,"",$2); if($2>m) m=$2} END{print m+0}' /var/lib/ai-host/dsh/results/task-0*.meta.json 2>/dev/null)"
  echo "dsh_supervisor_rss_mb=${sup_rss:-0}"
  echo "dsh_supervisor_rss_after_mb=${sup_rss_after:-0}"
  echo "out_sample=$(tail -1 /var/lib/ai-host/dsh/results/task-01.json 2>/dev/null | cut -c1-300)"
  free_after=$(awk '/MemAvailable/{printf "%d", $2/1024}' /proc/meminfo)
  echo "available_before_mb=${free_before} available_after_mb=${free_after} delta_mb=$((free_before - free_after))"
  sup_rss_after=$(awk '/^VmRSS:/{printf "%d", $2/1024}' "/proc/${sup_pid:-0}/status" 2>/dev/null || echo 0)
  echo "supervisor_rss_after_mb=${sup_rss_after:-0}"
  systemctl stop dsh-daemon 2>/dev/null || true
  systemctl stop mock-provider 2>/dev/null || true
else
  echo "dsh 未安装，跳过"
fi

if [ -x "$DSH_BIN" ]; then
  echo "node=$(node --version 2>&1)"
  echo "dsh_version=$("$DSH_BIN" --version 2>&1 | head -1)"
  dump_lines=$(timeout 90 "$DSH_BIN" --profile headless --dump-config 2>/dev/null | wc -l)
  echo "dsh_dump_config_lines=$dump_lines"
  echo "dsh_daemon_active=$(systemctl is-active dsh-daemon 2>&1)"
  journalctl -u dsh-daemon -b --no-pager -o cat 2>/dev/null | tail -5 || true
  # 无凭证时也要量出 dsh 进程的真实常驻内存：起一次 headless，3s 后采样 RSS
  if [ -z "${DEEPSEEK_API_KEY:-}" ]; then
    DSH_HOME=/var/lib/ai-host/dsh/home "$DSH_BIN" --profile headless --json "read /ai/system/info" \
      >/tmp/dsh-run.out 2>/tmp/dsh-run.err &
    DSH_PID=$!
    # 进程可能 1s 内就因为缺凭证退出，所以轮询取峰值 RSS
    dsh_rss=0
    for _ in $(seq 1 20); do
      v=$(awk '/^VmRSS:/{printf "%d", $2/1024}' "/proc/$DSH_PID/status" 2>/dev/null || echo 0)
      [ "${v:-0}" -gt "$dsh_rss" ] && dsh_rss=$v
      kill -0 "$DSH_PID" 2>/dev/null || break
      sleep 0.2
    done
    echo "dsh_process_peak_rss_mb=$dsh_rss（无凭证，任务不会完成，只量内存）"
    kill "$DSH_PID" 2>/dev/null || true
    wait "$DSH_PID" 2>/dev/null || true
    echo "dsh_run_err_tail=$(tail -2 /tmp/dsh-run.err 2>/dev/null | tr '\n' '|')"
  else
    echo "DEEPSEEK_API_KEY=set（真实任务路径可跑）"
  fi
else
  echo "dsh 未安装"
fi

hr; echo "## agent plugin smoke (node ↔ /ai)"
if command -v node >/dev/null 2>&1; then
  echo "node=$(node --version 2>&1)"
  AI_ROOT=/ai node /usr/local/lib/ai-host/plugin-fuse-os/smoke.mjs >/tmp/smoke.out 2>&1 &
  SMOKE_PID=$!
  node_rss=0
  for _ in $(seq 1 15); do
    v=$(awk '/^VmRSS:/{printf "%d", $2/1024}' "/proc/$SMOKE_PID/status" 2>/dev/null || echo 0)
    [ "${v:-0}" -gt "$node_rss" ] && node_rss=$v
    kill -0 "$SMOKE_PID" 2>/dev/null || break
    sleep 0.2
  done
  echo "node_agent_process_peak_rss_mb=${node_rss:-0}"
  wait $SMOKE_PID
  echo "node_agent_exit=$?"
  tail -30 /tmp/smoke.out || true
else
  echo "node 未安装，跳过"
fi

hr; echo "## 浏览器内存账 spike（单 Chromium + 裸 CDP）"
if [ -x /opt/chromium/chrome-linux/headless_shell ]; then
  echo "chromium_bin=present"
  echo "chromium_version=$(/opt/chromium/chrome-linux/headless_shell --version 2>&1 | head -1)"
  echo "net_probe=$(/opt/node/bin/node /usr/local/lib/ai-host/browser-spike/net-probe.mjs 2>&1 | tail -1)"
  echo "net_probe_layers=$(bash /usr/local/lib/ai-host/net-probe.sh 2>&1 | tail -1)"
  echo "dns_probe=$(getent hosts example.com 2>&1 | head -1)"
  echo "spike_start=$(date +%s)"
  timeout 300 /opt/node/bin/node /usr/local/lib/ai-host/browser-spike/run.mjs \
    >/tmp/browser-spike.json 2>/tmp/browser-spike.err
  echo "spike_rc=$?"
  echo "spike_end=$(date +%s)"
  echo "--- spike 结果 ---"
  cat /tmp/browser-spike.json 2>/dev/null | head -40
  echo "--- spike stderr 末 8 行 ---"
  tail -8 /tmp/browser-spike.err 2>/dev/null
  echo "--- chromium 错误详情 ---"
  cat /var/lib/ai-host/browser-spike/result.err.txt 2>/dev/null | tail -15
  pkill -f headless_shell 2>/dev/null || true
else
  echo "chromium 未安装，跳过"
fi

hr; echo "## /ai/browser 最小闭环（pool → new_space → evict → 再开）"
if [ -x /opt/chromium/chrome-linux/headless_shell ]; then
  systemctl start ai-browserd 2>/dev/null || true
  CHAIN="$(/opt/node/bin/node /usr/local/lib/ai-host/browser-pool/browser-chain.mjs 2>/tmp/browser-chain.err | tail -1)"
  echo "browser_chain=${CHAIN:-{\"ok\":false}}"
  echo "browser_chain_stderr=$(tail -3 /tmp/browser-chain.err 2>/dev/null | tr '\n' '|' | cut -c1-300)"
  systemctl stop ai-browserd 2>/dev/null || true
else
  echo "chromium 未安装，跳过"
fi

hr; echo "## 浏览器沙箱（安全红线：Chromium 不许关沙箱）"
ps -eo user,args= > /tmp/ai-ps.txt 2>/dev/null || true
BROWSER_LINES="$(grep -E 'headless_shell|/opt/chromium-full' /tmp/ai-ps.txt | grep -v grep || true)"
if echo "$BROWSER_LINES" | grep -q -- '--no-sandbox'; then
  echo "chrome_no_sandbox_flag=1"
else
  echo "chrome_no_sandbox_flag=0"
fi
echo "chrome_runs_as=$(echo "$BROWSER_LINES" | awk '{print $1}' | sort -u | tr '\n' ',' )"
echo "chrome_headless_ua=$(grep -c 'HeadlessChrome' /tmp/ai-ps.txt 2>/dev/null || echo 0)"
echo "browserd_active=$(systemctl is-active ai-browserd 2>/dev/null || true)"

hr; echo "## OOM 保护（4GB 目标：先杀网页，绝不杀 AI）"
fpid=$(systemctl show -p MainPID --value ai-fused 2>/dev/null | tr -dc '0-9')
echo "oom_ai_fused=$(cat /proc/${fpid:-0}/oom_score_adj 2>/dev/null || echo na)"
cpid=$(pgrep -f headless_shell | head -1)
echo "oom_chrome=$(cat /proc/${cpid:-0}/oom_score_adj 2>/dev/null || echo na)"

hr; echo "## boot time (kernel)"

awk '/^btime/{printf "btime=%s (%s)\n", $2, strftime("%F %T", $2)}' /proc/stat || true
echo "uptime_sec=$(awk '{printf "%d", $1}' /proc/uptime)"
echo "===AI_CI_REPORT_END==="

# ---- 屏幕上留一帧可截屏的画面（tty1，getty 已在本镜像里禁用）----
RAM_MB=$(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo)
USED_MB=$(awk '/MemTotal/{t=$2}/MemAvailable/{a=$2}END{printf "%d", (t-a)/1024}' /proc/meminfo)
BOOT_TXT=$(systemd-analyze 2>/dev/null | tr '\n' '|')
{
  printf '\033[2J\033[H'
  printf '\n\n'
  printf '   +------------------------------------------------+\n'
  printf '   |            A I   H O S T   O S   (CI)          |\n'
  printf '   |     minimal immutable base / phase 1 probe     |\n'
  printf '   +------------------------------------------------+\n\n'
  printf '        HOST      %s\n' "$(hostname)"
  printf '        KERNEL    %s\n' "$(uname -r)"
  printf '        RAM       %s MB total / %s MB used\n' "$RAM_MB" "$USED_MB"
  printf '        BOOT      %s\n' "$BOOT_TXT"
  printf '\n'
  printf '        /ai       not mounted yet (ai-fused lands in Phase 1)\n'
  printf '        SLICES    ai-core / ai-ui / ai-browser\n'
  printf '\n'
  printf '        ===AI_CI_SCREEN_SHOWN===\n'
} >/dev/tty1 2>/dev/null || true

echo "===AI_CI_READY==="
sleep "$HOLD"

# 收掉临时探针
for s in ai-ui ai-browser; do
  systemctl stop "ai-ci-probe-${s//-/_}.service" >/dev/null 2>&1 || true
done

sync
echo "===AI_CI_POWEROFF==="
systemctl poweroff --no-block 2>/dev/null || poweroff -f
