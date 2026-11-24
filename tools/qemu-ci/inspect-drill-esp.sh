#!/usr/bin/env bash
# 检查回滚演练盘的 ESP 内容（条目文件名里的 tries 前缀是关键证据）。
set -uo pipefail
W=/srv/ai-host-os/run/rollback-drill
RAW=$W/drill.raw
MP=/srv/ai-host-os/build/drill-esp
[ -f "$W/disk.qcow2" ] || { echo "没有 disk.qcow2"; exit 1; }
qemu-img convert -O raw "$W/disk.qcow2" "$RAW"
L=$(losetup -f --show -P "$RAW")
sleep 1
mkdir -p "$MP"
if mount -o ro "${L}p1" "$MP"; then
  echo "== loader.conf =="; cat "$MP/loader/loader.conf"
  echo "== entries =="; ls -1 "$MP/loader/entries/"
  for f in "$MP"/loader/entries/*; do echo "--- $(basename "$f") ---"; grep -E '^(title|options)' "$f"; done
  umount "$MP"
else
  echo "ESP 挂载失败"
fi
losetup -d "$L"
rm -f "$RAW"
