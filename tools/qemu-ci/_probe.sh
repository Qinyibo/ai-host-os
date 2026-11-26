#!/usr/bin/env bash
# 复现 step3 的 scp 报错（本轮自建，用完删）
set -uo pipefail
K=/srv/ai-host-os/hot/id_ed25519
STATE=/srv/ai-host-os/run/demo-flow
SCP="scp -q -i $K -P 2224 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
mkdir -p "$STATE"
echo "--- 1) heredoc 写文件 ---"
cat > "$STATE/_probe.sh" <<'EOF'
set -u
echo probe-ok
EOF
ls -l "$STATE/_probe.sh"
echo "--- 2) scp（stdin 关闭）---"
$SCP "$STATE/_probe.sh" root@127.0.0.1:/tmp/_probe.sh </dev/null; echo "scp_rc=$?"
echo "--- 3) 远端执行 ---"
ssh -i "$K" -p 2224 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1 'bash /tmp/_probe.sh'; echo "ssh_rc=$?"
