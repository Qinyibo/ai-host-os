#!/usr/bin/env bash
# 临时探针：查 demo guest 内任务与浏览器空间状态（不参与交付，用完删除）
set -u
SSH="ssh -p 2224 -o StrictHostKeyChecking=no -o ConnectTimeout=8 root@127.0.0.1"
$SSH 'bash -s' <<'EOS'
echo "== tasks dir =="
ls -t /ai/tasks 2>/dev/null | head -4
for t in $(ls -t /ai/tasks 2>/dev/null | head -2); do
  echo "-- $t"
  cat "/ai/tasks/$t/status" 2>/dev/null | head -c 300
  echo
done
echo "== browserd =="
systemctl is-active ai-browserd
ls -l /ai/browser/ 2>/dev/null | head -6
echo "== audit tail =="
tail -6 /var/lib/ai-host/audit/events.jsonl 2>/dev/null | cut -c1-150
echo "== pool =="
cat /run/ai-host/pool.json 2>/dev/null | head -c 500
echo
echo "== new_space waiters =="
ss -ltnp 2>/dev/null | grep -E '9334|/ai/browser' | head -3
EOS
