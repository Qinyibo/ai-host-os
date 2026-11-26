#!/usr/bin/env bash
set -u
cd /mnt/d/AI-Host-OS
K=/srv/ai-host-os/hot/id_ed25519
ssh -i "$K" -p 2224 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 root@127.0.0.1 \
  'grep app_id /tmp/tree-now.txt' > docs/evidence/ui/tree-foot.txt 2>/dev/null
printf 'foot_windows=%s\n' "$(grep -c 'app_id.*foot' docs/evidence/ui/tree-foot.txt)" >> docs/evidence/ui/tree-foot.txt
cat docs/evidence/ui/tree-foot.txt
rm -f tools/qemu-ci/_st.sh tools/qemu-ci/_tree.sh
git add -A
git commit -q -m "feat(ui): 四张 UI 验收图（开始菜单真展开 + 搜索过滤 + foot 窗口 + 无翻译气泡）+ 断言版 ui-shots-v3 + tree-foot.txt 证据"
git log --oneline -1
