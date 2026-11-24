#!/bin/bash
# QEMU-CI 采集探针：在 guest 内抓开机耗时 / 内存 / journald 错误，
# 打到串口（console）与 /var/lib/ai-host/ci/report.txt，然后自动关机。
# 宿主用 ===AI_CI_*=== 标记切分串口日志。
set -uo pipefail

REPORT=/var/lib/ai-host/ci/report.txt
HOLD="${AI_CI_HOLD_SECS:-30}"
mkdir -p /var/lib/ai-host/ci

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

hr; echo "## free -m"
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

hr; echo "## /ai virtual tree (ai-fused 尚未实现，Phase 1 只验证挂载点存在)"
ls -la /ai 2>&1 || true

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
