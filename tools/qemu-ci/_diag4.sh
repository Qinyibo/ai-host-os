#!/usr/bin/env bash
# 只看 step3 的子进程与阻塞点（本轮自建，用完删）
set -u
K=/srv/ai-host-os/hot/id_ed25519
SSH="ssh -i $K -p ${1:-2224} -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
$SSH 'P=$(pgrep -f /tmp/step3.sh | head -1); echo "step3 pid=$P"
echo "== 子孙进程 =="
ps -eo pid,ppid,stat,wchan:22,args --forest | awk -v p="$P" "index(\$0,p) || \$2==p" | head -12
echo "== 全部 cat/node 进程 =="
ps -eo pid,ppid,stat,wchan:22,args | grep -E "cat /ai|node -e" | grep -v grep | head -8
echo "== /ai/tasks 真目录 =="
ls -la /ai/tasks | head -10
echo "== 最近任务 id =="
cat /tmp/demo-task-id 2>/dev/null; echo
echo "== 该任务 status（5s 超时）=="
T=$(cat /tmp/demo-task-id 2>/dev/null); timeout 5 cat /ai/tasks/$T/status 2>&1; echo "rc=$?"' 2>&1
