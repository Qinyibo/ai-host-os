#!/usr/bin/env bash
# ime-step1-3.sh —— Chief 的四条里的 1-3：addon 状态缓存 / 目录与 soname / debug 日志
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STATE="$WORK/run/ime"
KEY="$WORK/hot/id_ed25519"
PORT="${IME_SSH_PORT:-2224}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"

cat > "$STATE/s123.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }
R=/run/ai-shell; W=wayland-1; H=/var/lib/ai-shell

echo "===== 1) addon 状态缓存 ====="
ls -la $H/.config/fcitx5/addon-state.conf 2>/dev/null || echo "no addon-state.conf (user)"
ls -la /var/lib/fcitx5/ 2>/dev/null | head -5 || echo "no /var/lib/fcitx5"
grep -i -E "pinyin|Disabled" $H/.config/fcitx5/addon-state.conf 2>/dev/null | head -10
echo "-- 删除缓存后重启 --"
rm -f $H/.config/fcitx5/addon-state.conf
[ -d /var/lib/fcitx5 ] && chown -R ai-shell:ai-shell /var/lib/fcitx5 && rm -f /var/lib/fcitx5/* 2>/dev/null
pkill -f fcitx5 2>/dev/null; sleep 2
AS "export HOME=$H XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=$W; setsid fcitx5 -d --verbose '*=5' > /tmp/fcitx5.log 2>&1 &"
sleep 6
echo "fcitx5=$(pgrep -xc fcitx5)"
echo -n "im="; AS "export HOME=$H XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=$W; fcitx5-remote -n 2>&1"; echo
echo -n "state="; AS "export HOME=$H XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=$W; fcitx5-remote 2>&1"; echo
grep "Loaded addon" /tmp/fcitx5.log | sed 's/.*Loaded addon //' | tr '\n' ' '; echo

echo "===== 2) addon 目录 + soname ====="
command -v fcitx5-diagnose && fcitx5-diagnose 2>&1 | grep -A8 -i "Addon directories" | head -14
echo "-- pinyin.conf 里的 Library= --"
grep -i "Library=" /usr/share/fcitx5/addon/pinyin.conf
echo "-- dlopen 的 soname 是否真的有文件 --"
ldconfig -p | grep -i -e "libpinyin" -e "libIMEPinyin" | head -6
ls -l /usr/lib/x86_64-linux-gnu/libpinyin.so* /usr/lib/x86_64-linux-gnu/fcitx5/libpinyin.so 2>/dev/null

echo "===== 3) debug 日志里的 pinyin / dlopen ====="
pkill -f fcitx5 2>/dev/null; sleep 2
AS "export HOME=$H XDG_RUNTIME_DIR=$R WAYLAND_DISPLAY=$W FCITX_LOG_LEVEL=debug; setsid fcitx5 -r -d > /tmp/fcitx5-dbg.log 2>&1 &"
sleep 6
grep -i -E "pinyin|dlopen|failed|AddonDirectory" /tmp/fcitx5-dbg.log 2>/dev/null | head -25
echo "-- 日志行数 --"; wc -l /tmp/fcitx5-dbg.log 2>/dev/null
EOS
scp_ok=0
for _ in 1 2 3; do $SCP "$STATE/s123.sh" root@127.0.0.1:/tmp/s123.sh && { scp_ok=1; break; }; sleep 1; done
[ "$scp_ok" = "1" ] || { log "scp 失败"; exit 1; }
log "第 1-3 条：缓存 / 目录与 soname / debug 日志"
$SSH 'bash /tmp/s123.sh' 2>&1 | sed 's/^/  /'
