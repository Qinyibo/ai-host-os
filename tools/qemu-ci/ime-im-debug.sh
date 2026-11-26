#!/usr/bin/env bash
# ime-im-debug.sh —— Q3b 最后一块取证：合成器有没有把输入上下文「激活」给 fcitx5
#
# 两侧都开 WAYLAND_DEBUG：Chromium 侧看 client 有没有 enable / 收 commit_string，
# fcitx5 侧看它有没有 bind zwp_input_method_manager_v2（get_input_method）以及有没有
# 收到 activate / grab_keyboard。三种结果对应三种修法，见 docs/OPEN-QUESTIONS.md Q3b。
#
# 打字用 QMP 真按键（不走 CDP 注入），每次间隔 200ms。
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STAMP="$(date +%Y%m%d-%H%M%S)"; STATE="$WORK/run/ime-im"; OUT="$REPO/out/ime-im-$STAMP"
IMG="${DEMO_IMG:-$IMAGES/ai-host-os-demo.img}"; KEY="$WORK/hot/id_ed25519"; PORT="${IME_SSH_PORT:-2236}"
CDP_PORT=9338
QMP="$STATE/qmp.sock"; mkdir -p "$STATE" "$OUT" "$REPO/docs/evidence"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
ssh_run() { local c="$1" o; for _ in 1 2 3; do o=$($SSH "$c" 2>&1) && { printf '%s\n' "$o"; return 0; }; sleep 1; done; printf '%s\n' "$o"; return 1; }
cleanup() { local rc=${1:-$?}; trap - EXIT INT TERM; pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null; log "退出清理：VM 已停止"; exit "$rc"; }
trap cleanup EXIT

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

for f in ime-im-debug.sh ime-im-state.sh ime-im-switch.sh ime-launch.sh ime-test.html cdp-eval.mjs; do
  $SCP "$QCI/guest/$f" "root@127.0.0.1:/tmp/$f" >/dev/null 2>&1 || $SCP "$QCI/$f" "root@127.0.0.1:/tmp/$f" >/dev/null 2>&1
done
ssh_run 'cp -f /tmp/ime-test.html /tmp/ime.html; echo page_ready=$(test -s /tmp/ime.html && echo yes || echo no)' | sed 's/^/  /'

log "① fcitx5（WAYLAND_DEBUG=1）"
ssh_run "su -s /bin/bash ai-shell -c 'bash /tmp/ime-im-debug.sh ${IME_POPUP:-1}'" | tee "$OUT/01-fcitx.txt" | sed 's/^/  /'

log "② Chromium 最小页面（WAYLAND_DEBUG=1 + 组合 flag）"
ssh_run "su -s /bin/bash ai-shell -c 'bash /tmp/ime-launch.sh $CDP_PORT'" | tee "$OUT/02-launch.txt" | sed 's/^/  /'
sleep 2

# 把测试窗口挪到屏幕正中并给足大小，否则截图里只看得到右下角一角（看不清输入框与候选）
WPID=$(sed -n 's/^chrome_pid=\([0-9]*\).*/\1/p' "$OUT/02-launch.txt" | head -1)
if [ -n "${WPID:-}" ]; then
  ssh_run "su -s /bin/bash ai-shell -c 'export SWAYSOCK=\$(ls /run/ai-shell/sway-ipc.*.sock | head -1); \
    swaymsg \"[pid=$WPID] floating enable\" >/dev/null; \
    swaymsg \"[pid=$WPID] resize set 1000 640\" >/dev/null; \
    swaymsg \"[pid=$WPID] move position 140 80\" >/dev/null; \
    swaymsg \"[pid=$WPID] focus\" | head -1'" | sed 's/^/  /'
  sleep 1
fi

NODE='su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; /opt/node/bin/node'
cat > "$OUT/focus.js" <<'JS'
(() => { const t = document.getElementById('ai-input'); if (!t) return JSON.stringify({error:'NO_INPUT', url: location.href});
  t.focus();
  const r = t.getBoundingClientRect();
  return JSON.stringify({focused: document.activeElement && document.activeElement.id,
    has_focus: document.hasFocus(), rect: [Math.round(r.x), Math.round(r.y), Math.round(r.width), Math.round(r.height)],
    display: getComputedStyle(t).display, url: location.href}); })()
JS
cat > "$OUT/read.js" <<'JS'
(() => { const t = document.getElementById('ai-input');
  return JSON.stringify({value: t ? t.value : null, url: location.href}); })()
JS
$SCP "$OUT/focus.js" "root@127.0.0.1:/tmp/focus.js" >/dev/null 2>&1
$SCP "$OUT/read.js" "root@127.0.0.1:/tmp/read.js" >/dev/null 2>&1
FOCUS=$(ssh_run "$NODE /tmp/cdp-eval.mjs $CDP_PORT /tmp/focus.js\"" | tail -1)
echo "  focus: $FOCUS"; printf '%s' "$FOCUS" > "$OUT/03-focus.json"

# 可选：有活动上下文后把当前输入法切到 pinyin（上一轮实测上下文的当前输入法是 keyboard-us）
if [ -n "${IME_SWITCH:-}" ]; then
  log "②b 切换当前输入法 → $IME_SWITCH"
  ssh_run "su -s /bin/bash ai-shell -c 'bash /tmp/ime-im-switch.sh $IME_SWITCH'" | tee "$OUT/02b-switch.txt" | sed 's/^/  /'
  sleep 1
fi

log "③ QMP 真按键 nihao（每键 200ms）"
# 预热：第一发按键会被焦点切换吃掉（前两轮实测 'n' 丢失 → 拼音收到 'ihao' 非法音节），
# 先打一个 q 探明键盘真的通了，再用退格清掉，然后才开始正式输入。
python3 "$QCI/qmp-keys.py" "$QMP" "q" >/dev/null 2>&1
sleep 0.5
WARM=$(ssh_run "$NODE /tmp/cdp-eval.mjs $CDP_PORT /tmp/read.js\"" | tail -1); echo "  预热键: $WARM"
WARM_VAL=$(printf '%s' "$WARM" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("value") or "")
except Exception: print("")' 2>/dev/null)
if [ "$WARM_VAL" = "q" ]; then
  python3 "$QCI/qmp-keys.py" "$QMP" "backspace" >/dev/null 2>&1
else
  echo "  ！预热键结果是 ${WARM_VAL:-<空>}（不是 q），仍继续，按实际值判定"
fi
sleep 0.5
CLEAR=$(ssh_run "$NODE /tmp/cdp-eval.mjs $CDP_PORT /tmp/read.js\"" | tail -1); echo "  清空后: $CLEAR"
for ch in n i h a o; do
  python3 "$QCI/qmp-keys.py" "$QMP" "$ch" >/dev/null 2>&1
  sleep 0.2
done
sleep 2
MID=$(ssh_run "$NODE /tmp/cdp-eval.mjs $CDP_PORT /tmp/read.js\"" | tail -1); echo "  输入中: $MID"; printf '%s' "$MID" > "$OUT/04-mid.json"
ssh_run 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' >/dev/null 2>&1
$SCP "root@127.0.0.1:/tmp/shot.png" "$OUT/05-preedit.png" >/dev/null 2>&1

log "④ 按 1 选第一个候选（有词库才会出汉字；无词库 fcitx5 只会把裸拼音提交）"
python3 "$QCI/qmp-keys.py" "$QMP" "1" >/dev/null 2>&1
sleep 2
END1=$(ssh_run "$NODE /tmp/cdp-eval.mjs $CDP_PORT /tmp/read.js\"" | tail -1); echo "  选候选后: $END1"; printf '%s' "$END1" > "$OUT/07-candidate.json"
ssh_run 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' >/dev/null 2>&1
$SCP "root@127.0.0.1:/tmp/shot.png" "$OUT/08-candidate.png" >/dev/null 2>&1

log "⑤ 再补一个空格（确认上屏态）"
python3 "$QCI/qmp-keys.py" "$QMP" " " >/dev/null 2>&1
sleep 1
END=$(ssh_run "$NODE /tmp/cdp-eval.mjs $CDP_PORT /tmp/read.js\"" | tail -1); echo "  上屏后: $END"; printf '%s' "$END" > "$OUT/06-final.json"
ssh_run 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' >/dev/null 2>&1
$SCP "root@127.0.0.1:/tmp/shot.png" "$OUT/09-committed.png" >/dev/null 2>&1

log "⑤ 打字之后的 fcitx5 状态（是否出现输入上下文）"
ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/ime-im-state.sh"' | tee "$OUT/08-state.txt" | sed 's/^/  /'

$SCP "root@127.0.0.1:/tmp/fcitx5.log" "$OUT/fcitx5-wd.log" >/dev/null 2>&1
$SCP "root@127.0.0.1:/tmp/wd.log" "$OUT/chrome-wd.log" >/dev/null 2>&1

log "⑥ 协议层计数"
{
  echo "== fcitx5 侧（/tmp/fcitx5.log）=="
  for pat in 'zwp_input_method_manager_v2' 'get_input_method' 'zwp_input_method_v2' 'activate' 'deactivate' 'grab_keyboard' 'zwp_input_method_keyboard_grab_v2' 'commit_string' 'set_preedit_string'; do
    printf '%-34s %s\n' "$pat" "$(grep -c -- "$pat" "$OUT/fcitx5-wd.log" 2>/dev/null | tr -dc '0-9')"
  done
  echo "== Chromium 侧（/tmp/wd.log）=="
  for pat in 'zwp_text_input_v3' 'get_text_input' 'enable' 'show_input_panel' 'set_preedit_string' 'commit_string'; do
    printf '%-34s %s\n' "$pat" "$(grep -c -- "$pat" "$OUT/chrome-wd.log" 2>/dev/null | tr -dc '0-9')"
  done
} | tee "$OUT/09-counters.txt" | sed 's/^/  /'

echo "  --- fcitx5 侧 input-method 原文（前 14 行）---"
grep -nE 'zwp_input_method_manager_v2|zwp_input_method_v2@|zwp_input_method_keyboard_grab_v2@' "$OUT/fcitx5-wd.log" 2>/dev/null | head -14 | sed 's/^/    /'
echo "  --- Chromium 侧 text-input 原文（前 14 行）---"
grep -nE 'zwp_text_input_v3@[0-9]+\.(enable|disable|set_cursor_rectangle)|get_text_input' "$OUT/chrome-wd.log" 2>/dev/null | head -14 | sed 's/^/    /'

python3 - "$OUT/04-mid.json" "$OUT/07-candidate.json" "$OUT/06-final.json" <<'PY'
import json, sys
def load(p):
    try: return json.load(open(p))
    except Exception: return {}
for tag, p in zip(("输入中", "选候选后", "上屏后"), sys.argv[1:]):
    v = (load(p).get("value") or "")
    cjk = [c for c in v if "\u4e00" <= c <= "\u9fff"]
    print(f"  {tag}: value={v!r} 汉字={len(cjk)}")
PY
log "产物：$OUT"
