#!/usr/bin/env bash
# guest 侧 step3 卡点诊断（本轮自建，用完删）
set -u
K=/srv/ai-host-os/hot/id_ed25519
SSH="ssh -i $K -p ${1:-2224} -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
$SSH 'echo "== step3 进程 =="; pgrep -af "step3.sh" | grep -v pgrep
echo "== bash tree =="; ps -eo pid,ppid,stat,wchan:18,args | grep -E "step3|cat |bash" | grep -v grep | head -12
echo "== 最近 task =="; ls -t /ai/tasks 2>/dev/null | head -3
echo "== 最近 space =="; cat /ai/browser/pool 2>/dev/null | head -c 400; echo
echo "== ai-fused 线程栈（写阻塞？）=="; PID=$(pidof ai-fused); echo "fused pid=$PID"; cat /proc/$PID/wchan 2>/dev/null; echo
echo "== step3 脚本尾 =="; tail -5 /tmp/step3.sh 2>/dev/null' 2>&1
