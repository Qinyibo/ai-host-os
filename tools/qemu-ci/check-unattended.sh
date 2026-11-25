#!/usr/bin/env bash
# 无人值守检查：全链路脚本里不允许出现任何交互式等待。
set -uo pipefail
REPO=/mnt/d/AI-Host-OS
HITS=""
scan() {
  local f="$1"
  grep -HnE 'Read-Host|(^|[[:space:]])pause([[:space:]]|$)|read -p|input\(|prompt\(' "$f" 2>/dev/null \
    | grep -v 'check-unattended.sh' >>"$TMP" || true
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
