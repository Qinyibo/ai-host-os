#!/usr/bin/env bash
# ime-probe2.sh —— fcitx5 waylandim 是否拿到 input_method_manager_v2；以及焦点/输入法状态
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/ime"
KEY="$WORK/hot/id_ed25519"
PORT="${IME_SSH_PORT:-2224}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"

cat > "$STATE/ime-probe2-remote.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }
echo "== fcitx5 日志里的 waylandim / input method =="
grep -i -e "waylandim" -e "input_method" -e "input method" -e "ImManager" -e "zwp_input" /tmp/fcitx5.log 2>/dev/null | head -20
echo "== fcitx5 进程的 env =="
PID=$(pgrep -x fcitx5 | head -1); echo "pid=$PID"
tr '\0' '\n' < /proc/$PID/environ 2>/dev/null | grep -e WAYLAND_DISPLAY -e XDG_RUNTIME_DIR -e DBUS
echo "== 输入法状态 =="
AS "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; fcitx5-remote -n 2>&1; fcitx5-remote 2>&1"
echo "== sway 里谁有焦点 =="
export SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock | head -1)
su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 SWAYSOCK=$SWAYSOCK; swaymsg -t get_tree | grep -e focused -e app_id | head -12"
echo "== fcitx5 的 wayland 连接（ss/lsof）=="
ss -xp 2>/dev/null | grep -c wayland-1 || true
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/ime-probe2-remote.sh" root@127.0.0.1:/tmp/ime-probe2.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] || { log "scp 失败"; exit 1; }
$SSH 'bash /tmp/ime-probe2.sh' 2>&1 | sed 's/^/  /'
