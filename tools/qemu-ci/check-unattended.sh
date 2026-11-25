#!/usr/bin/env bash
# 无人值守检查：全链路脚本里不允许出现任何交互式等待。
set -uo pipefail
REPO=/mnt/d/AI-Host-OS
HITS=""
scan() {
  local f="$1"
  # `pause` 只算「独立命令」（行首或 ; 之后），并且排除注释行——
  # 任务六态里的 ctl 动作叫 pause/resume，出现在注释与 for 列表里不是交互等待。
  grep -HnE 'Read-Host|read -p|input\(|prompt\(|^[[:space:]]*pause([[:space:]]|$)|;[[:space:]]*pause([[:space:]]|$)' "$f" 2>/dev/null \
    | grep -v 'check-unattended.sh' \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' >>"$TMP" || true
}
TMP=$(mktemp)
for f in "$REPO"/tools/qemu-ci/*.sh "$REPO"/tools/qemu-ci/*.py \
         "$REPO"/services/*/*.sh "$REPO"/services/*/*.mjs \
         "$REPO"/os-image/bin/*.sh; do
  [ -f "$f" ] && scan "$f"
done
COUNT=$(wc -l <"$TMP")
if [ "$COUNT" -eq 0 ]; then
  echo '{"ok":true,"interactive_hits":0}'
else
  echo "{\"ok\":false,\"interactive_hits\":$COUNT,\"detail\":\"$(tr '\n' '|' <"$TMP" | cut -c1-300 | sed 's/"/\\"/g')\"}"
fi
rm -f "$TMP"
