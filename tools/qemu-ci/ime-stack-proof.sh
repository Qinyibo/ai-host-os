#!/usr/bin/env bash
# ime-stack-proof.sh —— ① 用最小页面证明整条 IME 链路（不在面板里证明）
#
# 页面：tools/qemu-ci/ime-test.html（只有一个 input#ai-input，没有任何重渲染）
# 参数：--ozone-platform=wayland --enable-wayland-ime --enable-features=WaylandTextInputV3
# 流程：fcitx5 干净会话 → 起窗口 → swaymsg 聚焦 → CDP 只做 focus → QMP 真键盘打 nihao → 空格上屏
# 判据：commit_string>0、set_preedit_string>0、输入框里出现中文（Python 判 \u4e00-\u9fff）
set -uo pipefail
source "$(dirname "$0")/lib.sh"
STAMP="$(date +%Y%m%d-%H%M%S)"; STATE="$WORK/run/ime-stack"; OUT="$REPO/out/ime-stack-$STAMP"
IMG="${DEMO_IMG:-$IMAGES/ai-host-os-demo.img}"; KEY="$WORK/hot/id_ed25519"; PORT="${IME_SSH_PORT:-2235}"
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

for f in ime-system.sh ime-launch.sh ime-test.html cdp-eval.mjs; do $SCP "$QCI/$f" "root@127.0.0.1:/tmp/$f" >/dev/null 2>&1; done
# ime-launch.sh 里写的是 file:///tmp/ime.html（历史路径），这里显式放一份，
# 否则页面会加载成 chrome-error://chromewebdata/（上一轮 #ai-input 为 null 就是这么来的）
ssh_run 'cp -f /tmp/ime-test.html /tmp/ime.html; echo page_ready=$(test -s /tmp/ime.html && echo yes || echo no)' | sed 's/^/  /'
cat > "$OUT/focus.js" <<'JS'
(() => { const t = document.getElementById('ai-input'); if (!t) return 'NO_INPUT';
  t.focus();
  const r = t.getBoundingClientRect();
  return JSON.stringify({focused: document.activeElement && document.activeElement.id,
    has_focus: document.hasFocus(), rect: [Math.round(r.x), Math.round(r.y), Math.round(r.width), Math.round(r.height)],
    display: getComputedStyle(t).display}); })()
JS
cat > "$OUT/read.js" <<'JS'
(() => { const t = document.getElementById('ai-input');
  return JSON.stringify({value: t ? t.value : null, url: location.href}); })()
JS
$SCP "$OUT/focus.js" "root@127.0.0.1:/tmp/focus.js" >/dev/null 2>&1
$SCP "$OUT/read.js" "root@127.0.0.1:/tmp/read.js" >/dev/null 2>&1

log "① fcitx5 干净会话"
ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/ime-system.sh"' | tee "$OUT/01-fcitx.txt" | sed 's/^/  /'

log "② 最小页面窗口（组合 flag + WAYLAND_DEBUG）"
ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/ime-launch.sh 9337"' | tee "$OUT/02-launch.txt" | sed 's/^/  /'
sleep 2
NODE='su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; /opt/node/bin/node'
FOCUS=$(ssh_run "$NODE /tmp/cdp-eval.mjs 9337 /tmp/focus.js\"" | tail -1)
echo "  focus: $FOCUS"

log "③ QMP 真键盘打 nihao → 空格上屏"
for ch in n i h a o; do
  python3 "$QCI/qmp-keys.py" "$QMP" "$ch" >/dev/null 2>&1
  sleep 0.2
done
sleep 2
ssh_run 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' >/dev/null 2>&1
$SCP "root@127.0.0.1:/tmp/shot.png" "$OUT/03-preedit.png" >/dev/null 2>&1
MID=$(ssh_run "$NODE /tmp/cdp-eval.mjs 9337 /tmp/read.js\"" | tail -1); echo "  输入中: $MID"
python3 "$QCI/qmp-keys.py" "$QMP" " " >/dev/null 2>&1
sleep 2
END=$(ssh_run "$NODE /tmp/cdp-eval.mjs 9337 /tmp/read.js\"" | tail -1); echo "  上屏后: $END"
printf '%s' "$END" > "$OUT/04-final.json"
ssh_run 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' >/dev/null 2>&1
$SCP "root@127.0.0.1:/tmp/shot.png" "$OUT/05-committed.png" >/dev/null 2>&1

$SCP "root@127.0.0.1:/tmp/wd.log" "$OUT/wd.log" >/dev/null 2>&1
{
  for pat in get_text_input 'zwp_text_input_v3' show_input_panel set_preedit_string commit_string; do
    printf '%-22s %s\n' "$pat" "$(grep -c "$pat" "$OUT/wd.log" 2>/dev/null | tr -dc '0-9')"
  done
} | tee "$OUT/06-counters.txt" | sed 's/^/  /'
echo "  --- preedit/commit 原文 ---"
grep -E 'set_preedit_string|commit_string' "$OUT/wd.log" 2>/dev/null | head -8 | sed 's/^/    /'

python3 - "$END" "$OUT/06-counters.txt" <<'PY'
import json, re, sys
d = json.loads(sys.argv[1]) if sys.argv[1].startswith("{") else {}
v = d.get("value") or ""
cjk = [c for c in v if "\u4e00" <= c <= "\u9fff"]
txt = open(sys.argv[2]).read()
def num(n):
    m = re.search(rf"^{n}\s+(\d+)", txt, re.M)
    return int(m.group(1)) if m else 0
commit, pre = num("commit_string"), num("set_preedit_string")
print(f"  判据：commit_string={commit} set_preedit_string={pre} 输入框={v!r} 汉字={len(cjk)}")
ok = commit > 0 and pre > 0 and cjk
print("  ✅ 整条链路通了（合成器 → text-input-v3 → fcitx5 → 上屏）" if ok else "  ❌ 未全中")
sys.exit(0 if ok else 1)
PY
RC=$?
if [ "$RC" = "0" ]; then
  cp -f "$OUT/03-preedit.png" "$REPO/docs/evidence/ime-stack-preedit.png"
  cp -f "$OUT/05-committed.png" "$REPO/docs/evidence/ime-stack.png"
  log "证据：docs/evidence/ime-stack.png（+ ime-stack-preedit.png）"
fi
log "产物：$OUT"
exit "$RC"
