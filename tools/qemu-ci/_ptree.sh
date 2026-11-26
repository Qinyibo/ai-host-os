#!/usr/bin/env bash
# 追 demo-flow 的父链（本轮自建，用完删）
set -u
for pid in "$@"; do
  echo "== $pid =="
  cur=$pid
  for _ in $(seq 1 8); do
    [ -d "/proc/$cur" ] || break
    printf '%s ppid=%s cmd=%s\n' "$cur" "$(awk '/^PPid/{print $2}' /proc/$cur/status 2>/dev/null)" "$(tr -d '\0' < /proc/$cur/cmdline 2>/dev/null | cut -c1-160)"
    cur=$(awk '/^PPid/{print $2}' /proc/$cur/status 2>/dev/null)
    [ "${cur:-1}" = "1" ] && break
  done
done
