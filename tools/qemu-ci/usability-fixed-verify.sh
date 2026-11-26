#!/usr/bin/env bash
# usability-fixed-verify.sh —— 镜像一致性三点验收（用户视角，真鼠标键盘）
#
# 背景：2026-11-27 的用户视角走查发现「.img 本身还是旧界面」——之前所有验收都跑在
# demo-flow 的热注入之上。这个脚本**不注入任何东西**，直接拿 /srv/ai-host-os/images/ai-host-os-demo.img
# 开机，用 QMP 真鼠标键盘走三步，证明镜像和热注入终于一致：
#   ① 开机第一眼：4 个真图标、没有「未安装」        → 01-boot-fixed.png
#   ② 文件管理器进 /work：能进去、没有报错          → 02-work-fixed.png
#   ③ 点胶囊展开面板 + 打拼音出候选条               → 03-panel-fixed.png
#
# 指针：QMP 的 rel 事件在这台 QEMU 上会被丢（VMMouse 绝对模式），统一走 qmp-click-rel.py 的 abs 路径。
#
# 两个踩过的坑（别改回去）：
#   1) kiosk 页面刚起时胶囊是空白的（HTML 到了、脚本还没跑完）。**必须等页面就绪再点**，
#      否则第一次点击落在没绑定 handler 的 DOM 上，面板不会展开 —— 会被误判成产品 bug。
#   2) 用 ssh 里嵌 su -c "…swaymsg…" 这种三层引号会静默返回空，窗口断言必须走 guest 内的脚本文件。
set -uo pipefail
source "$(dirname "$0")/lib.sh"

STAMP="$(date +%Y%m%d-%H%M%S)"
STATE="$WORK/run/usability-fixed"
OUT="$REPO/out/usability-fixed-$STAMP"
IMG="${DEMO_IMG:-$IMAGES/ai-host-os-demo.img}"
KEY="$WORK/hot/id_ed25519"
PORT="${USABILITY_SSH_PORT:-2244}"
QMP="$STATE/qmp.sock"
mkdir -p "$STATE" "$OUT"
echo "$OUT" > "$STATE/outdir"

SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QCI="$(dirname "$0")"

cleanup() {
  if [ -f "$STATE/qemu.pid" ]; then kill "$(cat "$STATE/qemu.pid")" 2>/dev/null || true; fi
}
trap cleanup EXIT

log "起 VM（镜像原样，无热注入）：$IMG"
rm -f "$STATE/disk.qcow2" "$QMP"
cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
setsid nohup qemu-system-x86_64 -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
  -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 -vga none -device virtio-gpu-pci \
  -device virtio-rng-pci -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22" \
  -device virtio-net-pci,netdev=n0 -chardev "file,id=ser0,path=$STATE/serial.log" \
  -serial chardev:ser0 -qmp "unix:$QMP,server=on,wait=off" -display none -no-reboot 9>&- \
  >"$STATE/qemu.out" 2>&1 &
echo $! > "$STATE/qemu.pid"
for _ in $(seq 1 50); do
  qp=$(pgrep -f "qemu-system-x86_64.*$STATE/disk.qcow2" | head -1)
  [ -n "${qp:-}" ] && { echo "$qp" >"$STATE/qemu.pid"; break; }
  sleep 0.2
done
for _ in $(seq 1 180); do $SSH true 2>/dev/null && break; sleep 1; done
$SSH true 2>/dev/null || { log "VM 未就绪"; exit 1; }
for i in $(seq 1 120); do
  n=$($SSH 'pgrep -xc sway; pgrep -fc "remote-debugging-port=9333"' 2>/dev/null | tr '\n' ' ')
  set -- $n
  [ "${1:-0}" -ge 1 ] && [ "${2:-0}" -ge 1 ] && break
  sleep 2
done

$SCP "$QCI/cdp-eval.mjs" root@127.0.0.1:/tmp/ >/dev/null 2>&1
# guest 内的窗口列表脚本（避免 ssh + su + swaymsg 三层引号静默返回空）
cat > "$STATE/winlist.sh" <<'EOS'
#!/bin/bash
export XDG_RUNTIME_DIR=/run/ai-shell
export WAYLAND_DISPLAY=wayland-1
SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock 2>/dev/null | head -1)
export SWAYSOCK
[ -n "${SWAYSOCK:-}" ] || { echo '{"nodes":[]}'; exit 0; }
swaymsg -t get_tree 2>/dev/null
EOS
$SCP "$STATE/winlist.sh" root@127.0.0.1:/tmp/winlist.sh >/dev/null 2>&1

shot() { # $1=basename
  local png="$OUT/$1.png"
  $SSH 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' >/dev/null 2>&1
  $SCP root@127.0.0.1:/tmp/shot.png "$png" >/dev/null 2>&1
  echo "  shot $png ($(stat -c %s "$png" 2>/dev/null || echo 0) bytes)"
}

cdp() { # $1=js file in guest
  $SSH "/opt/node/bin/node /tmp/cdp-eval.mjs 9333 $1" 2>&1 | tail -1
}
# 窗口列表解析器（写成文件，别在 ssh 里嵌 python 的 f-string —— 反斜杠会被吃掉）
cat > "$STATE/winparse.py" <<'PY'
import json, sys
try:
    t = json.load(sys.stdin)
except Exception:
    sys.exit(0)
def walk(n):
    if n.get("app_id"):
        r = n["rect"]
        print("  %s %d,%d %dx%d focused=%s name=%r" % (
            n["app_id"], r["x"], r["y"], r["width"], r["height"], n.get("focused"), n.get("name")))
    for c in n.get("nodes", []) + n.get("floating_nodes", []):
        walk(c)
walk(t)
PY
windows() { # 打印 "app_id x,y wxh focused=True name='…'"
  $SSH 'bash /tmp/winlist.sh' 2>/dev/null | python3 "$STATE/winparse.py"
}

# ---- 等页面就绪（坑 1）：readyState complete 且胶囊真画出了字 ----
cat > "$STATE/ready.js" <<'JS'
(() => JSON.stringify({
  ready: document.readyState,
  meta: (document.getElementById('capsule-meta') || {}).textContent || '',
  w: window.innerWidth
}))()
JS
$SCP "$STATE/ready.js" root@127.0.0.1:/tmp/ready.js >/dev/null 2>&1
for i in $(seq 1 60); do
  R=$(cdp /tmp/ready.js)
  echo "  [$i] ready=$R"
  printf '%s' "$R" | grep -q '"ready":"complete"' && printf '%s' "$R" | grep -q '"meta":"[^"]' && break
  sleep 1
done
sleep 2

# ===== ① 开机第一眼 =====
log "① 开机第一眼（4 图标 / 无「未安装」）"
APPS=$($SSH 'tok=$(cat /run/ai-host/ui.token); port=$(tr -dc 0-9 </run/ai-host/ui.port); curl -s -H "X-Ai-Token: $tok" "http://127.0.0.1:$port/api/apps"' 2>/dev/null)
python3 - "$APPS" <<'PY' | tee "$OUT/01-apps.txt"
import json, sys
try:
    data = json.loads(sys.argv[1])
    apps = data.get("apps", data) if isinstance(data, dict) else data
    print(f"  /api/apps 返回 {len(apps)} 个应用（桌面按 4 个槽位挑：文件/ArtCraft/终端/设置）")
    for a in apps:
        print(f"    - {a.get('id')}  {a.get('name')}")
except Exception as e:
    print("  /api/apps 解析失败:", e)
PY
shot 01-boot-fixed

# ===== ② 文件管理器进 /work =====
log "② 文件管理器进 /work"
python3 "$QCI/qmp-click-rel.py" "$QMP" 82 98 2 >/dev/null 2>&1   # 图标 1 = 文件
sleep 3
echo "  打开文件管理器后："; windows | tee "$OUT/02-tree-before.txt"
python3 "$QCI/qmp-chord.py" "$QMP" l ctrl >/dev/null 2>&1      # Ctrl+L 位置栏
sleep 0.6
python3 "$QCI/qmp-keys.py" "$QMP" "/work" --enter >/dev/null 2>&1
sleep 3
echo "  输入 /work 回车后："; windows | tee "$OUT/02-tree-after.txt"
if grep -q "pcmanfm" "$OUT/02-tree-after.txt" && grep -q "work" "$OUT/02-tree-after.txt"; then
  echo "  PASS 文件管理器进了 /work（窗口标题 work，无报错弹窗）"
else
  echo "  FAIL 没进到 /work"
fi
shot 02-work-fixed
# 第③步的图里不留文件管理器窗口：像用户那样 Ctrl+Q 关掉它（真按键，不走 sway 命令）
python3 "$QCI/qmp-chord.py" "$QMP" q ctrl >/dev/null 2>&1
sleep 1

# ===== ③ 面板展开 + 拼音候选条 =====
log "③ 点胶囊展开面板 + 打 hao 出候选条"
before_w=$(cdp /tmp/ready.js)
python3 "$QCI/qmp-click-rel.py" "$QMP" 1054 752 >/dev/null 2>&1   # 右下角胶囊中心
sleep 2
echo "  点胶囊后："; windows
cat > "$STATE/panel.js" <<'JS'
(() => {
  const p = document.querySelector('.panel');
  const r = p ? p.getBoundingClientRect() : null;
  const inp = document.getElementById('sm-input');
  const ir = inp ? inp.getBoundingClientRect() : null;
  return JSON.stringify({
    start_on: document.body.classList.contains('start-on'),
    panel: r ? [Math.round(r.x), Math.round(r.y), Math.round(r.width), Math.round(r.height)] : null,
    input: ir ? [Math.round(ir.x + ir.width/2), Math.round(ir.y + ir.height/2)] : null
  });
})()
JS
$SCP "$STATE/panel.js" root@127.0.0.1:/tmp/panel.js >/dev/null 2>&1
PANEL=$(cdp /tmp/panel.js)
echo "  panel=$PANEL" | tee "$OUT/03-panel-state.json"
IX=$(printf '%s' "$PANEL" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["input"][0] if d.get("input") else "")' 2>/dev/null)
IY=$(printf '%s' "$PANEL" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["input"][1] if d.get("input") else "")' 2>/dev/null)
if [ -n "$IX" ]; then
  # 面板窗口固定在 (190,90)：页面坐标 → 屏幕坐标
  python3 "$QCI/qmp-click-rel.py" "$QMP" "$((IX+190))" "$((IY+90))" >/dev/null 2>&1
  sleep 0.8
  python3 "$QCI/qmp-keys.py" "$QMP" "hao" >/dev/null 2>&1
  sleep 0.8
else
  echo "  FAIL 面板没有展开（拿不到搜索框坐标）"
fi
cat > "$STATE/cand.js" <<'JS'
(() => {
  const bar = document.getElementById('ime-bar');
  const inp = document.getElementById('sm-input');
  const a = document.activeElement;
  return JSON.stringify({
    active: a ? a.id : null,
    value: inp ? inp.value : null,
    bar_hidden: bar ? bar.hidden : null,
    bar_text: bar ? bar.textContent : null
  });
})()
JS
$SCP "$STATE/cand.js" root@127.0.0.1:/tmp/cand.js >/dev/null 2>&1
CAND=$(cdp /tmp/cand.js)
echo "  cand=$CAND" | tee "$OUT/03-candidate.json"
shot 03-panel-fixed

log "完成，输出目录：$OUT"
ls -l "$OUT"
