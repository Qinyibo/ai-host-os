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

hr; echo "## free -m"
free -m 2>&1 || true

hr; echo "## swaps (zram)"
cat /proc/swaps 2>&1 || true

hr; echo "## journald errors (this boot, priority<=err)"
journalctl -b -p err --no-pager -o short-iso 2>&1 | tail -50 || true
echo "journal_err_lines=$(journalctl -b -p err --no-pager 2>/dev/null | wc -l)"

hr; echo "## failed units"
systemctl --failed --no-legend --no-pager 2>&1 || true

hr; echo "## cgroups v2 slices"
systemd-cgls --no-pager -l 2>&1 | head -40 || true

hr; echo "## memory cgroup limits"
for s in ai-core.slice ai-ui.slice ai-browser.slice; do
  printf '%-16s max=%-10s current=%s\n' "$s" \
    "$(cat "/sys/fs/cgroup/$s/memory.max" 2>/dev/null || echo absent)" \
    "$(cat "/sys/fs/cgroup/$s/memory.current" 2>/dev/null || echo absent)"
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
sync
echo "===AI_CI_POWEROFF==="
systemctl poweroff --no-block 2>/dev/null || poweroff -f
