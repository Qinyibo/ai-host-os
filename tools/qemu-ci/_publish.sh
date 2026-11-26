#!/usr/bin/env bash
# 把快照轮的六幕证据发布到仓库（本轮自建，用完删）
set -u
S=/srv/ai-host-os/run/snap-20261126T142552
D=/mnt/d/AI-Host-OS/docs/evidence/demo-flow
cp -f "$S"/*.png "$D"/
cp -f "$S/demo-flow.json" /mnt/d/AI-Host-OS/docs/evidence/demo-flow.json
ls -l "$D"
cd /mnt/d/AI-Host-OS || exit 1
git add -A
git commit -q -m "chore(demo): 快照轮（14:25:52）六幕证据入库：02 待机看板 / 04 manual 卡 / 06 done+结果页"
git log --oneline -1
git status --porcelain
