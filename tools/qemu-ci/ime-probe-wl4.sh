#!/usr/bin/env bash
# ime-probe-wl4.sh —— Chief 指定的两件事，一次 VM 跑完：
#   A) 把 --enable-wayland-ime 加进 kiosk 真实启动参数后，WAYLAND_DEBUG=1 抓那五个计数，
#      并真打拼音看能不能出汉字（出汉字 → Q3b 结案：启动参数漏了）
#   B) foot 对照（native text-input-v3 客户端）：能出汉字 → fcitx5 整套是活的，排除"栈坏了"分支
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STAMP="$(date +%Y%m%d-%H%M%S)"; STATE="$WORK/run/ime-wl4"; OUT="$REPO/out/ime-wl4-$STAMP"
IMG="${DEMO_IMG:-$IMAGES/ai-host-os-demo.img}"; KEY="$WORK/hot/id_ed25519"; PORT="${IME_SSH_PORT:-2230}"
QMP="$STATE/qmp.sock"; mkdir -p "$STATE" "$OUT"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
ssh_run() { local c="$1" o; for _ in 1 2 3; do o=$($SSH "$c" 2>&1) && { printf '%s\n' "$o"; return 0; }; sleep 1; done; printf '%s\n' "$o"; return 1; }
cjk() { python3 - "$1" <<'PY'
import sys
v = sys.argv[1] if len(sys.argv) > 1 else ""
c = [x for x in v if "\u4e00" <= x <= "\u9fff"]
print(f"    值={v!r} CJK={len(c)} {''.join(c)}")
sys.exit(0 if c else 1)
PY
}
cleanup() { local rc=${1:-$?}; trap - EXIT INT TERM; pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null; log "退出清理：VM 已停止"; exit "$rc"; }
trap cleanup EXIT
trap 'cleanup 130' INT

log "启动 VM（ssh $PORT）"
rm -f "$STATE/disk.qcow2" "$QMP"; cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
setsid nohup qemu-system-x86_64 -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
  -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 -vga none -device virtio-gpu-pci \
  -device virtio-rng-pci -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22" \
  -device virtio-net-pci,netdev=n0 -chardev "file,id=ser0,path=$STATE/serial.log" \
  -serial chardev:ser0 -qmp "unix:$QMP,server=on,wait=off" -display none -no-reboot 9>&- >"$STATE/qemu.out" 2>&1 &
for _ in $(seq 1 180); do $SSH true 2>/dev/null && break; sleep 1; done
$SSH true 2>/dev/null || die "VM 未就绪"
ssh_run 'for i in $(seq 1 90); do pgrep -x sway >/dev/null 2>&1 && break; sleep 1; done; echo sway=$(pgrep -xc sway)' | sed 's/^/  /'

for f in ime-setup.sh kiosk-ime-debug.sh ime-native.sh; do $SCP "$QCI/$f" "root@127.0.0.1:/tmp/$f" >/dev/null 2>&1; done
$SCP "$QCI/cdp-eval.mjs" "root@127.0.0.1:/tmp/cdp-eval.mjs" >/dev/null 2>&1
cat > "$OUT/focus.js" <<'JS'
(() => { const el = document.getElementById('ai-input'); if (!el) return 'NO_INPUT';
  el.click(); el.focus(); el.value = '';
  return JSON.stringify({focused: document.activeElement === el, tag: document.activeElement && document.activeElement.id}); })()
JS
$SCP "$OUT/focus.js" "root@127.0.0.1:/tmp/focus.js" >/dev/null 2>&1
# 新的 ai-shell-window.sh（带 --enable-wayland-ime）注入真实路径
$SCP "$REPO/os-image/bin/ai-shell-window.sh" "root@127.0.0.1:/usr/local/lib/ai-host/ai-shell-window.sh" >/dev/null 2>&1
ssh_run 'chmod 755 /tmp/ime-setup.sh /tmp/kiosk-ime-debug.sh /tmp/ime-native.sh /usr/local/lib/ai-host/ai-shell-window.sh' >/dev/null 2>&1

# ---- fcitx5 先起来（窗口必须在 IME 之后启动才看得到协议）----
log "① fcitx5（写死 profile）"
ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/ime-setup.sh"' >"$OUT/01-fcitx.txt" 2>&1
echo "  im=$(sed -n 's/^im=//p' "$OUT/01-fcitx.txt" | head -1) state=$(sed -n 's/^state=//p' "$OUT/01-fcitx.txt" | head -1)"

# ---- A) kiosk 真实窗口（带 flag）+ WAYLAND_DEBUG ----
log "② kiosk 真实窗口重启（ai-shell-window.sh 已加 --enable-wayland-ime），WAYLAND_DEBUG=1"
ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/kiosk-ime-debug.sh"' | tee "$OUT/02-kiosk.txt" | sed 's/^/  /'
# 展开面板 → 聚焦 AI 输入框 → 真打拼音
PORT_UI=$(ssh_run 'cat /run/ai-host/ui.port' | tr -dc '0-9'); TOK_UI=$(ssh_run 'cat /run/ai-host/ui.token' | tr -dc 'a-zA-Z0-9_')
ssh_run "P=$PORT_UI; T=$TOK_UI; curl -s -X POST -H \"X-Ai-Token: \$T\" -H 'Content-Type: application/json' -d '{\"op\":\"expand\"}' http://127.0.0.1:\$P/api/panel" >/dev/null 2>&1
sleep 3
echo -n "  聚焦："; ssh_run 'su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; /opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/focus.js"' | tail -1
sleep 2
python3 "$QCI/qmp-keys.py" "$QMP" "nihao" >/dev/null 2>&1
sleep 2
ssh_run 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' >/dev/null 2>&1
$SCP "root@127.0.0.1:/tmp/shot.png" "$OUT/03-kiosk-candidates.png" >/dev/null 2>&1
python3 "$QCI/qmp-keys.py" "$QMP" " " >/dev/null 2>&1
sleep 2
VAL=$(ssh_run 'su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; /opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/read-input.js"' 2>/dev/null | tail -1)
log "  kiosk AI 输入框回读：[$VAL]"
$SCP "root@127.0.0.1:/tmp/wd-kiosk.log" "$OUT/wd-kiosk.log" >/dev/null 2>&1
{
  echo "wd-kiosk.log 字节: $(stat -c%s "$OUT/wd-kiosk.log" 2>/dev/null || echo 0)"
  for pat in get_text_input 'zwp_text_input_v3' 'show_input_panel' set_preedit_string commit_string; do
    printf '%-22s %s\n' "$pat" "$(grep -c "$pat" "$OUT/wd-kiosk.log" 2>/dev/null | tr -dc '0-9')"
  done
} | tee "$OUT/04-counters.txt" | sed 's/^/  /'
KIOSK_OK=0; cjk "$VAL" && KIOSK_OK=1

# ---- B) foot 对照 ----
log "③ foot 对照（native text-input-v3 客户端）"
ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/ime-native.sh"' | tee "$OUT/05-foot.txt" | sed 's/^/  /'
python3 "$QCI/qmp-keys.py" "$QMP" "nihao" >/dev/null 2>&1
sleep 2
python3 "$QCI/qmp-keys.py" "$QMP" " " >/dev/null 2>&1
sleep 1
python3 "$QCI/qmp-keys.py" "$QMP" "ret" >/dev/null 2>&1
sleep 2
NATIVE=$(ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/ime-native.sh read"' | tr -d '\r')
printf '%s' "$NATIVE" > "$OUT/06-foot-value.txt"
log "  foot 里打出来的内容：[$NATIVE]"
FOOT_OK=0; cjk "$NATIVE" && FOOT_OK=1
$SCP "root@127.0.0.1:/tmp/wd-kiosk.log" "$OUT/wd-kiosk.log" >/dev/null 2>&1

log "结论：kiosk_chinese=$KIOSK_OK foot_chinese=$FOOT_OK · 产物 $OUT"
[ "$KIOSK_OK" = "1" ] && exit 0 || exit 1
