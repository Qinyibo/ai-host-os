#!/usr/bin/env bash
# ime-system-final.sh —— Q3b 最后一跳：fcitx5 干净会话 + 真键盘事件，判据三条一起看
#   commit_string>0 / set_preedit_string>0 / 输入框出现中文
#
# 关键点（Chief 2026-11-26 定的）：
#   - fcitx5 用 dbus-run-session 起在自己的会话总线上（ime-system.sh），远端状态用同一个总线查；
#   - **CDP 只做 focus**，按键全部走 QMP（send-key），这样才经过 wl_keyboard → sway →
#     zwp_text_input_v3 → fcitx5，而不是被 Input.insertText 直接塞进 DOM；
#   - preflight 第一条：页面 URL 的端口必须等于当前 ui.port，且 DOM 里有 #sm-input
#     （上一轮 #sm-input 为 null 就是端口/页面不匹配）。
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STAMP="$(date +%Y%m%d-%H%M%S)"; STATE="$WORK/run/ime-sys"; OUT="$REPO/out/ime-sys-$STAMP"
IMG="${DEMO_IMG:-$IMAGES/ai-host-os-demo.img}"; KEY="$WORK/hot/id_ed25519"; PORT="${IME_SSH_PORT:-2234}"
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
log "VM 就绪"

# --- 注入（UI 含 pinyin-table.js；ai-fused 白名单；kiosk 组合 flag）---
for f in ime-system.sh kiosk-ime-debug.sh cdp-eval.mjs; do $SCP "$QCI/$f" "root@127.0.0.1:/tmp/$f" >/dev/null 2>&1; done
$SCP -r "$REPO/os-image/ui/." "root@127.0.0.1:/usr/share/ai-host/ui/" >/dev/null 2>&1
$SCP "$WORK/artifacts/rust-target/release/ai-fused" "root@127.0.0.1:/usr/local/bin/ai-fused.new" >/dev/null 2>&1
$SCP "$REPO/os-image/bin/ai-shell-window.sh" "root@127.0.0.1:/usr/local/lib/ai-host/ai-shell-window.sh" >/dev/null 2>&1
cat > "$OUT/focus-only.js" <<'JS'
(() => { const i = document.getElementById('sm-input'); if (!i) return 'NO_INPUT';
  i.focus(); return (document.activeElement && document.activeElement.id === 'sm-input') ? 'FOCUSED' : 'NOT_FOCUSED'; })()
JS
cat > "$OUT/read-search.js" <<'JS'
(() => { const i = document.getElementById('sm-input'); const b = document.getElementById('ime-bar');
  return JSON.stringify({value: i ? i.value : null, bar: b ? !b.hidden : null,
    url: location.href, has_input: !!i}); })()
JS
cat > "$OUT/page-probe.js" <<'JS'
(() => JSON.stringify({url: location.href, has_input: !!document.getElementById('sm-input'),
  title: document.title, ready: document.readyState}))()
JS
for f in focus-only.js read-search.js page-probe.js; do $SCP "$OUT/$f" "root@127.0.0.1:/tmp/$f" >/dev/null 2>&1; done

# --- preflight：新 ai-fused + 干净 chrome ---
log "P) preflight"
ssh_run 'mv -f /usr/local/bin/ai-fused.new /usr/local/bin/ai-fused; chmod 755 /usr/local/bin/ai-fused /usr/local/lib/ai-host/ai-shell-window.sh /tmp/ime-system.sh
  systemctl stop ai-shell-kiosk 2>/dev/null || true
  pkill -f "[c]hromium-full" 2>/dev/null || true; sleep 3
  echo chrome_after_kill=$(pgrep -fc "[c]hromium-full")
  grep -c "sm-input" /usr/share/ai-host/ui/index.html
  systemctl restart ai-fused; for i in $(seq 1 60); do [ -s /run/ai-host/ui.port ] && break; sleep 1; done
  echo ui_port=$(cat /run/ai-host/ui.port)' | sed 's/^/  /'

# --- ① fcitx5 干净会话 ---
log "① fcitx5（dbus-run-session + 固定 HOME/XDG_CONFIG_HOME）"
ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/ime-system.sh"' | tee "$OUT/01-fcitx.txt" | sed 's/^/  /'

# --- 起 kiosk（组合 flag + WAYLAND_DEBUG）---
log "② kiosk 重启（--enable-wayland-ime + --enable-features=WaylandTextInputV3）"
ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/kiosk-ime-debug.sh"' | tee "$OUT/02-kiosk.txt" | sed 's/^/  /'

# --- preflight：页面 URL 端口 == ui.port 且 #sm-input 在 DOM ---
P=$(ssh_run 'cat /run/ai-host/ui.port' | tr -dc '0-9')
T=$(ssh_run 'cat /run/ai-host/ui.token' | tr -dc 'a-zA-Z0-9_')
NODE='su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; /opt/node/bin/node'
PROBE=$(ssh_run "$NODE /tmp/cdp-eval.mjs 9333 /tmp/page-probe.js\"" | tail -1)
echo "  页面: $PROBE"
case "$PROBE" in *"\"has_input\":true"*) : ;; *) log "FAIL: 页面里没有 #sm-input（端口/页面不匹配），停止"; exit 1 ;; esac
case "$PROBE" in *":$P/"*) : ;; *) log "WARN: 页面端口与 ui.port($P) 不一致：$PROBE" ;; esac

# --- 展开面板 → CDP 只做 focus ---
ssh_run "P=$P; T=$T; curl -s -X POST -H \"X-Ai-Token: \$T\" -H 'Content-Type: application/json' -d '{\"op\":\"expand\"}' http://127.0.0.1:\$P/api/panel" >/dev/null 2>&1
sleep 3
# 开始菜单（搜索框所在）
cat > "$OUT/open-menu.js" <<'JS'
(() => { const m = document.getElementById('startmenu'); if (!m) return 'NO_MENU';
  m.hidden = false; document.body.classList.add('start-on');
  const i = document.getElementById('sm-input'); i.focus(); i.value = '';
  return (document.activeElement && document.activeElement.id === 'sm-input') ? 'FOCUSED' : 'NOT_FOCUSED'; })()
JS
$SCP "$OUT/open-menu.js" "root@127.0.0.1:/tmp/open-menu.js" >/dev/null 2>&1
echo -n "  focus: "; ssh_run "$NODE /tmp/cdp-eval.mjs 9333 /tmp/open-menu.js\"" | tail -1
sleep 1

# --- 真键盘事件（QMP，逐键 200ms）---
log "③ 真键盘打字 nihao（QMP send-key，200ms/键），然后空格上屏"
for ch in n i h a o; do
  python3 "$QCI/qmp-keys.py" "$QMP" "$ch" >/dev/null 2>&1
  sleep 0.2
done
sleep 2
ssh_run 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' >/dev/null 2>&1
$SCP "root@127.0.0.1:/tmp/shot.png" "$OUT/03-preedit.png" >/dev/null 2>&1
MID=$(ssh_run "$NODE /tmp/cdp-eval.mjs 9333 /tmp/read-search.js\"" | tail -1); echo "  输入中: $MID"
python3 "$QCI/qmp-keys.py" "$QMP" " " >/dev/null 2>&1
sleep 2
END=$(ssh_run "$NODE /tmp/cdp-eval.mjs 9333 /tmp/read-search.js\"" | tail -1); echo "  上屏后: $END"
printf '%s' "$END" > "$OUT/04-final.json"
ssh_run 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' >/dev/null 2>&1
$SCP "root@127.0.0.1:/tmp/shot.png" "$OUT/05-committed.png" >/dev/null 2>&1

# --- 判据：五计数 + 中文 ---
$SCP "root@127.0.0.1:/tmp/wd-kiosk.log" "$OUT/wd-kiosk.log" >/dev/null 2>&1
{
  for pat in get_text_input 'zwp_text_input_v3' show_input_panel set_preedit_string commit_string; do
    printf '%-22s %s\n' "$pat" "$(grep -c "$pat" "$OUT/wd-kiosk.log" 2>/dev/null | tr -dc '0-9')"
  done
} | tee "$OUT/06-counters.txt" | sed 's/^/  /'
echo "  --- 日志里的 preedit/commit 原文（前 6 行）---"
grep -E 'set_preedit_string|commit_string' "$OUT/wd-kiosk.log" 2>/dev/null | head -6 | sed 's/^/    /'

python3 - "$OUT/04-final.json" "$OUT/06-counters.txt" <<'PY'
import json, re, sys
d = json.loads(open(sys.argv[1]).read().strip())
v = d.get("value") or ""
cjk = [c for c in v if "\u4e00" <= c <= "\u9fff"]
txt = open(sys.argv[2]).read()
def num(name):
    m = re.search(rf"^{name}\s+(\d+)", txt, re.M)
    return int(m.group(1)) if m else 0
commit, preedit = num("commit_string"), num("set_preedit_string")
print(f"  判据：commit_string={commit} set_preedit_string={preedit} 输入框={v!r} 汉字={len(cjk)}")
ok = commit > 0 and preedit > 0 and cjk
print("  ✅ 三条全中：系统级中文输入打通" if ok else "  ❌ 未全中，见上面日志原文")
sys.exit(0 if ok else 1)
PY
RC=$?
if [ "$RC" = "0" ]; then
  cp -f "$OUT/03-preedit.png" "$REPO/docs/evidence/ime-system-preedit.png"
  cp -f "$OUT/05-committed.png" "$REPO/docs/evidence/ime-system.png"
  log "证据：docs/evidence/ime-system.png（+ ime-system-preedit.png）"
fi
log "产物：$OUT"
exit "$RC"
