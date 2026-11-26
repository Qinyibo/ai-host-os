#!/usr/bin/env bash
# 临时探针：查 demo 轮次卡在哪（不参与交付，用完删除）
set -u
KEY=/srv/ai-host-os/hot/id_ed25519
STATE=/srv/ai-host-os/run/demo-flow
echo "== now: $(date '+%H:%M:%S') =="
echo "== demo procs =="
ps -eo pid,ppid,etime,args --no-headers | grep -E 'demo-flow\.sh|qemu-system' | grep -v grep | cut -c1-110
echo "== state dir =="
ls -l "$STATE" 2>/dev/null | head -12
echo "== blocked pids =="
for p in $(pgrep -f 'demo-flow\.sh' 2>/dev/null); do
  echo "pid=$p wchan=$(cat /proc/$p/wchan 2>/dev/null) state=$(awk '{print $3}' /proc/$p/stat 2>/dev/null)"
  ls -l "/proc/$p/fd" 2>/dev/null | tail -3
done
echo "== guest =="
ssh -i "$KEY" -p 2224 -o StrictHostKeyChecking=no -o ConnectTimeout=8 root@127.0.0.1 'bash -s' <<'EOS' 2>&1 | head -40
echo "-- tasks"
ls -t /ai/tasks 2>/dev/null | head -4
for t in $(ls -t /ai/tasks 2>/dev/null | head -2); do
  echo "-- $t"
  cat "/ai/tasks/$t/status" 2>/dev/null | head -c 300
  echo
done
echo "-- browserd: $(systemctl is-active ai-browserd)"
echo "-- audit"
tail -6 /var/lib/ai-host/audit/events.jsonl 2>/dev/null | cut -c1-140
echo "-- pool"
head -c 400 /run/ai-host/pool.json 2>/dev/null
echo
EOS
