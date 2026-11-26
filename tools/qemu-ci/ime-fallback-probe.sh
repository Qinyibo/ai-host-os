#!/usr/bin/env bash
# ime-fallback-probe.sh —— 验证页面内拼音兜底：搜索框打 nihao → 候选条 → 数字键上屏 → 回读汉字
#
# 这不依赖系统输入法（Q3b 已证明 Chromium 这条链路走不通），只验证我们自己的那一层。
# 产物：docs/evidence/ime-fallback.png（候选条 + 汉字在搜索框里）
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STAMP="$(date +%Y%m%d-%H%M%S)"; STATE="$WORK/run/ime-fb"; OUT="$REPO/out/ime-fb-$STAMP"
IMG="${DEMO_IMG:-$IMAGES/ai-host-os-demo.img}"; KEY="$WORK/hot/id_ed25519"; PORT="${IME_SSH_PORT:-2231}"
QMP="$STATE/qmp.sock"; mkdir -p "$STATE" "$OUT"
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
log "VM 就绪，注入新 UI + ai-fused"

# 注入：ui 目录（含 pinyin-table.js）+ ai-fused（静态白名单多了 pinyin-table.js）
$SCP -r "$REPO/os-image/ui/." "root@127.0.0.1:/usr/share/ai-host/ui/" >/dev/null 2>&1
$SCP "$WORK/artifacts/rust-target/release/ai-fused" "root@127.0.0.1:/usr/local/bin/ai-fused.new" >/dev/null 2>&1
$SCP "$QCI/cdp-eval.mjs" "root@127.0.0.1:/tmp/cdp-eval.mjs" >/dev/null 2>&1
cat > "$OUT/open-menu.js" <<'JS'
(() => { const m = document.getElementById('startmenu'); m.hidden = false; document.body.classList.add('start-on');
  const i = document.getElementById('sm-input'); i.focus(); i.value = '';
  return JSON.stringify({menu: !m.hidden, focused: document.activeElement && document.activeElement.id, has_focus: document.hasFocus()}); })()
JS
cat > "$OUT/read-search.js" <<'JS'
(() => { const i = document.getElementById('sm-input'); const b = document.getElementById('ime-bar');
  return JSON.stringify({value: i ? i.value : null, bar: b ? !b.hidden : null,
    cands: b ? Array.from(b.querySelectorAll('.ime-cand')).map(e => e.textContent) : []}); })()
JS
$SCP "$OUT/open-menu.js" "root@127.0.0.1:/tmp/open-menu.js" >/dev/null 2>&1
$SCP "$OUT/read-search.js" "root@127.0.0.1:/tmp/read-search.js" >/dev/null 2>&1
$SCP "$QCI/cdp-type.mjs" "root@127.0.0.1:/tmp/cdp-type.mjs" >/dev/null 2>&1
printf "(() => 'noop')()\n" > "$OUT/noop.js"
$SCP "$OUT/noop.js" "root@127.0.0.1:/tmp/noop.js" >/dev/null 2>&1

ssh_run 'mv -f /usr/local/bin/ai-fused.new /usr/local/bin/ai-fused; chmod 755 /usr/local/bin/ai-fused
  systemctl stop ai-shell-kiosk 2>/dev/null; pkill -x sway 2>/dev/null; pkill -f "[c]hrome-linux/chrome" 2>/dev/null; sleep 2
  systemctl restart ai-fused; for i in $(seq 1 60); do [ -s /run/ai-host/ui.port ] && break; sleep 1; done
  systemctl start ai-shell-kiosk
  for i in $(seq 1 90); do pgrep -x sway >/dev/null && pgrep -f "chrome .*--app=" >/dev/null && break; sleep 1; done
  echo ui_port=$(cat /run/ai-host/ui.port) sway=$(pgrep -xc sway) chrome=$(pgrep -fc "chrome .*--app=")' | sed 's/^/  /'
sleep 6

# 面板展开（搜索框在开始菜单里）
P=$(ssh_run 'cat /run/ai-host/ui.port' | tr -dc '0-9'); T=$(ssh_run 'cat /run/ai-host/ui.token' | tr -dc 'a-zA-Z0-9_')
ssh_run "P=$P; T=$T; curl -s -X POST -H \"X-Ai-Token: \$T\" -H 'Content-Type: application/json' -d '{\"op\":\"expand\"}' http://127.0.0.1:\$P/api/panel" >/dev/null 2>&1
sleep 3
# 必须让面板窗口拿到 sway 的键盘焦点，否则 QMP 的按键进不了页面（上一轮就是漏了这步）
ssh_run 'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; S=\$(ls /run/ai-shell/sway-ipc.*.sock|head -1); SWAYSOCK=\$S swaymsg \"[app_id=\\\"chrome-.*\\\"] focus\""' | sed 's/^/  sway focus: /'
sleep 2
echo -n "  打开开始菜单 + 聚焦搜索框："
ssh_run 'su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; /opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/open-menu.js"' | tail -1
sleep 2
# 真打字改用 CDP（不依赖 sway 的键盘焦点链路）：先用 open-menu.js 聚焦搜索框，再逐字符派发键盘事件
ssh_run 'su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; /opt/node/bin/node /tmp/cdp-type.mjs 9333 /tmp/open-menu.js nihao"' | tail -1 | sed 's/^/  打字: /'
sleep 2
echo -n "  候选状态："
ssh_run 'su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; /opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/read-search.js"' | tail -1 | tee "$OUT/01-cands.txt"
ssh_run 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' >/dev/null 2>&1
$SCP "root@127.0.0.1:/tmp/shot.png" "$OUT/02-candidates.png" >/dev/null 2>&1
# 数字键 1 选第一个候选（同样走 CDP 键盘事件）
ssh_run 'su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; /opt/node/bin/node /tmp/cdp-type.mjs 9333 /tmp/noop.js 1"' >/dev/null 2>&1
sleep 2
VAL=$(ssh_run 'su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; /opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/read-search.js"' | tail -1)
printf '%s' "$VAL" > "$OUT/03-committed.txt"
log "  上屏后搜索框：$VAL"
ssh_run 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' >/dev/null 2>&1
$SCP "root@127.0.0.1:/tmp/shot.png" "$OUT/04-committed.png" >/dev/null 2>&1

python3 - "$VAL" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    print("  读不到状态：", sys.argv[1][:120]); sys.exit(1)
v = d.get("value") or ""
cjk = [c for c in v if "\u4e00" <= c <= "\u9fff"]
print(f"  搜索框值={v!r} 汉字={len(cjk)} {''.join(cjk)}  候选条={d.get('bar')}")
sys.exit(0 if cjk else 1)
PY
if [ $? -eq 0 ]; then
  cp -f "$OUT/02-candidates.png" "$REPO/docs/evidence/ime-fallback-candidates.png"
  cp -f "$OUT/04-committed.png" "$REPO/docs/evidence/ime-fallback.png"
  log "✅ 兜底生效：证据 docs/evidence/ime-fallback.png（+ ime-fallback-candidates.png）"
  exit 0
fi
log "❌ 兜底没生效，产物在 $OUT"
exit 1
