#!/usr/bin/env bash
# ime-js-diag.sh —— 只诊断一件事：#sm-input 存在、窗口 has_focus=true，为什么 focus() 不生效，
# 然后用可用的方式把 `nihao` 打进搜索框，走通我们的拼音兜底并出图。
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STAMP="$(date +%Y%m%d-%H%M%S)"; STATE="$WORK/run/ime-js"; OUT="$REPO/out/ime-js-$STAMP"
IMG="${DEMO_IMG:-$IMAGES/ai-host-os-demo.img}"; KEY="$WORK/hot/id_ed25519"; PORT="${IME_SSH_PORT:-2233}"
QMP="$STATE/qmp.sock"; mkdir -p "$STATE" "$OUT" "$REPO/docs/evidence"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
ssh_run() { local c="$1" o; for _ in 1 2 3; do o=$($SSH "$c" 2>&1) && { printf '%s\n' "$o"; return 0; }; sleep 1; done; printf '%s\n' "$o"; return 1; }
cleanup() { local rc=${1:-$?}; trap - EXIT INT TERM; pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null; exit "$rc"; }
trap cleanup EXIT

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
ssh_run 'for i in $(seq 1 90); do pgrep -x sway >/dev/null 2>&1 && pgrep -f "chrome .*--app=" >/dev/null 2>&1 && break; sleep 1; done; echo ready sway=$(pgrep -xc sway) chrome=$(pgrep -fc "chrome .*--app=")' | sed 's/^/  /'

# 上传新 UI（含 pinyin-table.js）
$SCP -r "$REPO/os-image/ui/." "root@127.0.0.1:/usr/share/ai-host/ui/" >/dev/null 2>&1
$SCP "$WORK/artifacts/rust-target/release/ai-fused" "root@127.0.0.1:/usr/local/bin/ai-fused.new" >/dev/null 2>&1
$SCP "$QCI/cdp-eval.mjs" "root@127.0.0.1:/tmp/cdp-eval.mjs" >/dev/null 2>&1
$SCP "$QCI/cdp-type.mjs" "root@127.0.0.1:/tmp/cdp-type.mjs" >/dev/null 2>&1

cat > "$OUT/diag.js" <<'JS'
(() => {
  const i = document.getElementById('sm-input');
  const m = document.getElementById('startmenu');
  if (!i) return JSON.stringify({input: null});
  m.hidden = false; document.body.classList.add('start-on');
  const before = document.activeElement && document.activeElement.tagName + '#' + document.activeElement.id;
  i.focus();
  const after1 = document.activeElement && document.activeElement.tagName + '#' + document.activeElement.id;
  i.click();
  const after2 = document.activeElement && document.activeElement.tagName + '#' + document.activeElement.id;
  const r = i.getBoundingClientRect();
  return JSON.stringify({
    input_exists: true, before: before, after_focus: after1, after_click: after2,
    disabled: i.disabled, readOnly: i.readOnly, tabIndex: i.tabIndex,
    rect: [Math.round(r.x), Math.round(r.y), Math.round(r.width), Math.round(r.height)],
    visible: r.width > 0 && r.height > 0, display: getComputedStyle(i).display,
    menu_hidden: m.hidden, has_focus: document.hasFocus(),
    btn_id: (document.activeElement && document.activeElement.id) || (document.activeElement && document.activeElement.tagName),
  });
})()
JS
$SCP "$OUT/diag.js" "root@127.0.0.1:/tmp/diag.js" >/dev/null 2>&1
cat > "$OUT/type-into.js" <<'JS'
(() => { const i = document.getElementById('sm-input'); if (!i) return 'NO_INPUT';
  i.focus(); return document.activeElement === i ? 'FOCUSED' : 'NOT_FOCUSED'; })()
JS
$SCP "$OUT/type-into.js" "root@127.0.0.1:/tmp/type-into.js" >/dev/null 2>&1
cat > "$OUT/read-search.js" <<'JS'
(() => { const i = document.getElementById('sm-input'); const b = document.getElementById('ime-bar');
  return JSON.stringify({value: i ? i.value : null, bar: b ? !b.hidden : null,
    cands: b ? Array.from(b.querySelectorAll('.ime-cand')).map(e => e.textContent) : []}); })()
JS
$SCP "$OUT/read-search.js" "root@127.0.0.1:/tmp/read-search.js" >/dev/null 2>&1

ssh_run 'mv -f /usr/local/bin/ai-fused.new /usr/local/bin/ai-fused; chmod 755 /usr/local/bin/ai-fused
  systemctl stop ai-shell-kiosk 2>/dev/null || true; pkill -f "[c]hromium-full" 2>/dev/null || true; sleep 3
  systemctl restart ai-fused; for i in $(seq 1 60); do [ -s /run/ai-host/ui.port ] && break; sleep 1; done
  systemctl start ai-shell-kiosk
  for i in $(seq 1 90); do pgrep -x sway >/dev/null && pgrep -f "chrome .*--app=" >/dev/null && break; sleep 1; done
  chown -R ai-shell:ai-shell /usr/share/ai-host/ui 2>/dev/null || true
  echo ui_port=$(cat /run/ai-host/ui.port) chrome=$(pgrep -fc "[c]hromium-full")' | sed 's/^/  /'
sleep 5
P=$(ssh_run 'cat /run/ai-host/ui.port' | tr -dc '0-9'); T=$(ssh_run 'cat /run/ai-host/ui.token' | tr -dc 'a-zA-Z0-9_')
ssh_run "P=$P; T=$T; curl -s -X POST -H \"X-Ai-Token: \$T\" -H 'Content-Type: application/json' -d '{\"op\":\"expand\"}' http://127.0.0.1:\$P/api/panel" >/dev/null 2>&1
sleep 3
NODE='su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; /opt/node/bin/node'
echo "  诊断：" ; ssh_run "$NODE /tmp/cdp-eval.mjs 9333 /tmp/diag.js\"" | tail -1 | tee "$OUT/01-diag.json" | sed 's/^/    /'
# 用 CDP 打字（cdp-type 会先跑 type-into.js 聚焦，并锁定含 #sm-input 的 target）
echo "  打字："; ssh_run "$NODE /tmp/cdp-type.mjs 9333 /tmp/type-into.js nihao sm-input\"" | tail -1 | sed 's/^/    /'
sleep 2
S1=$(ssh_run "$NODE /tmp/cdp-eval.mjs 9333 /tmp/read-search.js\"" | tail -1); printf '%s' "$S1" > "$OUT/02-cands.json"
echo "  候选：$S1"
ssh_run 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' >/dev/null 2>&1
$SCP "root@127.0.0.1:/tmp/shot.png" "$OUT/03-candidates.png" >/dev/null 2>&1
if python3 - "$OUT/02-cands.json" <<'PY'
import json, sys
d = json.loads(open(sys.argv[1]).read().strip())
c = d.get("cands") or []
print(f"    bar={d.get('bar')} n={len(c)} {c}")
sys.exit(0 if (d.get("bar") and len(c) >= 3) else 1)
PY
then
  echo "  数字键 1 选第一个候选"
  printf "(() => 'noop')()\n" > "$OUT/noop.js"; $SCP "$OUT/noop.js" "root@127.0.0.1:/tmp/noop.js" >/dev/null 2>&1
  ssh_run "$NODE /tmp/cdp-type.mjs 9333 /tmp/noop.js 1 sm-input\"" >/dev/null 2>&1
  sleep 2
  S2=$(ssh_run "$NODE /tmp/cdp-eval.mjs 9333 /tmp/read-search.js\"" | tail -1); printf '%s' "$S2" > "$OUT/04-committed.json"
  python3 - "$OUT/04-committed.json" <<'PY'
import json, sys
d = json.loads(open(sys.argv[1]).read().strip())
v = d.get("value") or ""
c = [x for x in v if "\u4e00" <= x <= "\u9fff"]
print(f"  搜索框={v!r} 汉字={len(c)} {''.join(c)}")
sys.exit(0 if c else 1)
PY
  RC=$?
  ssh_run 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' >/dev/null 2>&1
  $SCP "root@127.0.0.1:/tmp/shot.png" "$OUT/05-committed.png" >/dev/null 2>&1
  if [ "$RC" = "0" ]; then
    cp -f "$OUT/03-candidates.png" "$REPO/docs/evidence/ime-js.png"
    cp -f "$OUT/05-committed.png" "$REPO/docs/evidence/ime-js-committed.png"
    log "✅ 证据：docs/evidence/ime-js.png（候选条）+ ime-js-committed.png（中文上屏）"
  fi
  exit "$RC"
fi
log "❌ 候选条没出现，诊断见 $OUT/01-diag.json"
exit 1
