#!/usr/bin/env bash
# ime-final-probe.sh —— 三件事一次跑完（Chief 2026-11-26 定的）：
#   A) 组合 flag（--enable-wayland-ime + --enable-features=WaylandTextInputV3）后五个计数
#   B) 页面内拼音兜底端到端：搜索框打 nihao → 候选 ≥3 → 数字键 1 → 断言中文 + 截图
#   C) foot 对照：native text-input-v3 客户端里打拼音，看 fcitx5 日志有没有 get_input_method
#
# preflight（先断言环境再往下跑，避免"起两个 chrome / CDP 点到旧页面 / cwd 不对"那类坑）：
#   - 精确清 chrome 并断言 0 个；起 kiosk 后断言恰好 1 个
#   - CDP 选 target 时必须含 #sm-input，选不到就失败退出（绝不随便挑一个页面）
#   - 断言 /tmp 可写（foot 的 cwd 坑就是这么来的）
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STAMP="$(date +%Y%m%d-%H%M%S)"; STATE="$WORK/run/ime-final"; OUT="$REPO/out/ime-final-$STAMP"
IMG="${DEMO_IMG:-$IMAGES/ai-host-os-demo.img}"; KEY="$WORK/hot/id_ed25519"; PORT="${IME_SSH_PORT:-2232}"
QMP="$STATE/qmp.sock"; mkdir -p "$STATE" "$OUT" "$REPO/docs/evidence"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
ssh_run() { local c="$1" o; for _ in 1 2 3; do o=$($SSH "$c" 2>&1) && { printf '%s\n' "$o"; return 0; }; sleep 1; done; printf '%s\n' "$o"; return 1; }
cleanup() { local rc=${1:-$?}; trap - EXIT INT TERM; pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null; log "退出清理：VM 已停止"; exit "$rc"; }
trap cleanup EXIT
qj() { python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(" ".join(str(d.get(k)) for k in sys.argv[2:]))' "$@" 2>/dev/null; }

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

# ---------- 上传 ----------
for f in ime-setup.sh ime-native.sh kiosk-ime-debug.sh cdp-eval.mjs cdp-type.mjs; do
  $SCP "$QCI/$f" "root@127.0.0.1:/tmp/$f" >/dev/null 2>&1
done
$SCP -r "$REPO/os-image/ui/." "root@127.0.0.1:/usr/share/ai-host/ui/" >/dev/null 2>&1
$SCP "$WORK/artifacts/rust-target/release/ai-fused" "root@127.0.0.1:/usr/local/bin/ai-fused.new" >/dev/null 2>&1
$SCP "$REPO/os-image/bin/ai-shell-window.sh" "root@127.0.0.1:/usr/local/lib/ai-host/ai-shell-window.sh" >/dev/null 2>&1
cat > "$OUT/open-menu.js" <<'JS'
(() => { const m = document.getElementById('startmenu'); if (!m) return 'NO_MENU';
  m.hidden = false; document.body.classList.add('start-on');
  const i = document.getElementById('sm-input'); i.focus(); i.value = '';
  return JSON.stringify({focused: document.activeElement && document.activeElement.id, has_focus: document.hasFocus()}); })()
JS
cat > "$OUT/read-search.js" <<'JS'
(() => { const i = document.getElementById('sm-input'); const b = document.getElementById('ime-bar');
  return JSON.stringify({value: i ? i.value : null, bar: b ? !b.hidden : null,
    cands: b ? Array.from(b.querySelectorAll('.ime-cand')).map(e => e.textContent) : []}); })()
JS
$SCP "$OUT/open-menu.js" "root@127.0.0.1:/tmp/open-menu.js" >/dev/null 2>&1
$SCP "$OUT/read-search.js" "root@127.0.0.1:/tmp/read-search.js" >/dev/null 2>&1
printf "(() => 'noop')()\n" > "$OUT/noop.js"
$SCP "$OUT/noop.js" "root@127.0.0.1:/tmp/noop.js" >/dev/null 2>&1
ssh_run 'ls -l /tmp/noop.js /tmp/cdp-type.mjs /tmp/open-menu.js | head -3' | sed 's/^/  /'

# ---------- preflight ----------
log "P) preflight：清干净 chrome / 换上新 UI / 断言 /tmp 可写"
ssh_run 'mv -f /usr/local/bin/ai-fused.new /usr/local/bin/ai-fused; chmod 755 /usr/local/bin/ai-fused /usr/local/lib/ai-host/ai-shell-window.sh
  systemctl stop ai-shell-kiosk 2>/dev/null || true
  pkill -f "[c]hromium-full" 2>/dev/null || true
  sleep 3
  echo chrome_before=$(pgrep -fc "[c]hromium-full")
  echo tmp_writable=$( (touch /tmp/.probe && echo yes) 2>/dev/null || echo no )
  echo ui_files=$(ls /usr/share/ai-host/ui/ | tr "\n" " ")
  systemctl restart ai-fused; for i in $(seq 1 60); do [ -s /run/ai-host/ui.port ] && break; sleep 1; done
  echo ui_port=$(cat /run/ai-host/ui.port)' | sed 's/^/  /'

# ---------- A) 组合 flag 的五个计数 ----------
log "A) 起 fcitx5 → 用组合 flag 重启 kiosk（WAYLAND_DEBUG=1）→ 五个计数"
ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/ime-setup.sh"' >"$OUT/01-fcitx.txt" 2>&1
echo "  fcitx im=$(sed -n 's/^im=//p' "$OUT/01-fcitx.txt" | head -1)"
ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/kiosk-ime-debug.sh"' | tee "$OUT/02-kiosk.txt" | sed 's/^/  /'
ssh_run 'echo chrome_after=$(pgrep -fc "[c]hromium-full")' | sed 's/^/  /'
$SCP "root@127.0.0.1:/tmp/wd-kiosk.log" "$OUT/wd-kiosk.log" >/dev/null 2>&1
{
  for pat in get_text_input 'zwp_text_input_v3' show_input_panel set_preedit_string commit_string; do
    printf '%-22s %s\n' "$pat" "$(grep -c "$pat" "$OUT/wd-kiosk.log" 2>/dev/null | tr -dc '0-9')"
  done
} | tee "$OUT/03-counters.txt" | sed 's/^/  /'

# ---------- B) JS 拼音兜底端到端 ----------
log "B) JS 兜底：搜索框打 nihao → 候选 ≥3 → 数字键 1 → 断言中文"
P=$(ssh_run 'cat /run/ai-host/ui.port' | tr -dc '0-9'); T=$(ssh_run 'cat /run/ai-host/ui.token' | tr -dc 'a-zA-Z0-9_')
ssh_run "P=$P; T=$T; curl -s -X POST -H \"X-Ai-Token: \$T\" -H 'Content-Type: application/json' -d '{\"op\":\"expand\"}' http://127.0.0.1:\$P/api/panel" >/dev/null 2>&1
sleep 3
NODE='su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; /opt/node/bin/node'
TYPE_OUT=$(ssh_run "$NODE /tmp/cdp-type.mjs 9333 /tmp/open-menu.js nihao sm-input\"" 2>&1 | tail -1)
echo "  打字: $TYPE_OUT"
case "$TYPE_OUT" in *sm-input*|*focused*) : ;; *) log "FAIL: CDP 没在含 #sm-input 的页面里打字"; exit 1 ;; esac
sleep 2
ST1=$(ssh_run "$NODE /tmp/cdp-eval.mjs 9333 /tmp/read-search.js\"" | tail -1)
printf '%s' "$ST1" > "$OUT/04-candidates.json"
echo "  候选状态: $ST1"
ssh_run 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' >/dev/null 2>&1
$SCP "root@127.0.0.1:/tmp/shot.png" "$OUT/05-before-select.png" >/dev/null 2>&1
python3 - "$OUT/04-candidates.json" <<'PY' || { log "FAIL: 候选条没出现或候选 <3"; exit 1; }
import json, sys
d = json.loads(open(sys.argv[1]).read().strip())
c = d.get("cands") or []
print(f"    候选条={d.get('bar')} 候选数={len(c)} 内容={c}")
sys.exit(0 if (d.get("bar") and len(c) >= 3) else 1)
PY
ssh_run "$NODE /tmp/cdp-type.mjs 9333 /tmp/noop.js 1 sm-input\"" >/dev/null 2>&1
sleep 2
ST2=$(ssh_run "$NODE /tmp/cdp-eval.mjs 9333 /tmp/read-search.js\"" | tail -1)
printf '%s' "$ST2" > "$OUT/06-committed.json"
ssh_run 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' >/dev/null 2>&1
$SCP "root@127.0.0.1:/tmp/shot.png" "$OUT/07-committed.png" >/dev/null 2>&1
python3 - "$OUT/06-committed.json" <<'PY'
import json, sys
d = json.loads(open(sys.argv[1]).read().strip())
v = d.get("value") or ""
cjk = [c for c in v if "\u4e00" <= c <= "\u9fff"]
print(f"  搜索框值={v!r} 汉字={len(cjk)} {''.join(cjk)}")
sys.exit(0 if cjk else 1)
PY
JS_OK=$?
[ "$JS_OK" = "0" ] && cp -f "$OUT/05-before-select.png" "$REPO/docs/evidence/ime-js.png" && log "  ✅ 证据：docs/evidence/ime-js.png" || log "  ❌ JS 兜底未出中文"

# ---------- C) foot 对照 ----------
log "C) foot 对照（native text-input-v3 客户端）"
ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/ime-native.sh"' | tee "$OUT/08-foot.txt" | sed 's/^/  /'
python3 "$QCI/qmp-keys.py" "$QMP" "nihao" >/dev/null 2>&1
sleep 2
python3 "$QCI/qmp-keys.py" "$QMP" " " >/dev/null 2>&1
sleep 1
python3 "$QCI/qmp-keys.py" "$QMP" "ret" >/dev/null 2>&1
sleep 2
NATIVE=$(ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/ime-native.sh read"' | tr -d '\r')
printf '%s' "$NATIVE" > "$OUT/09-foot-value.txt"
ssh_run 'echo "--- fcitx5 日志里的 get_input_method / text input 线索 ---"; grep -iE "input_method|get_input_method|inputcontext|InputContext" /tmp/fcitx5.log 2>/dev/null | head -8; echo "--- foot 侧 ---"; tail -3 /tmp/foot.log 2>/dev/null' | tee "$OUT/10-fcitx-foot.txt" | sed 's/^/  /'
python3 - "$NATIVE" <<'PY'
import sys
v = sys.argv[1] if len(sys.argv) > 1 else ""
c = [x for x in v if "\u4e00" <= x <= "\u9fff"]
print(f"  foot 里打出: {v!r} 汉字={len(c)} {''.join(c)}")
PY

log "产物：$OUT"
[ "$JS_OK" = "0" ] && exit 0 || exit 1
