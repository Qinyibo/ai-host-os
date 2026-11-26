#!/usr/bin/env bash
# ime-check.sh —— 在 ime VM 里查 sway/fcitx5 状态并（必要时）拉起
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/ime"
KEY="$WORK/hot/id_ed25519"
PORT="${IME_SSH_PORT:-2224}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
$SSH 'echo "sway=$(pgrep -xc sway || echo 0) fcitx5=$(pgrep -xc fcitx5 || echo 0)"
ls /run/ai-shell/ 2>/dev/null | head -5
tail -5 /tmp/sway.log 2>/dev/null
tail -5 /tmp/fcitx5.log 2>/dev/null' 2>&1
