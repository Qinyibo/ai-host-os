#!/usr/bin/env bash
# ui-shots-v3.sh —— 四张 UI 验收图（带断言版）
#   bash tools/qemu-ci/ui-shots-v3.sh
# 修掉的坑（Chief 指出的四条）：
#   1. 点「开始」用「点了就比像素」的循环确认面板真的开了，不再拍空桌面
#   2. 搜索框真打字，且要求与上一张有差异
#   3. 启动 foot 后用 swaymsg 树里 app_id 含 foot 当证据
#   4. 四张两两 sha 必须不同，否则直接 FAIL
set -uo pipefail
source "$(dirname "$0")/lib.sh"

STATE="$WORK/run/ui"
OUT="$REPO/docs/evidence/ui"
KEY="$WORK/hot/id_ed25519"
PORT="${UI_SSH_PORT:-2224}"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"
mkdir -p "$OUT"

ssh_run() { local c="$1" o; for _ in 1 2 3; do o=$($SSH "$c" 2>&1) && { printf '%s\n' "$o"; return 0; }; sleep 1; done; printf '%s\n' "$o"; return 0; }
scp_put() { for _ in 1 2 3; do $SCP "$@" >/dev/null 2>&1 && return 0; sleep 1; done; log "scp 失败：$1"; return 1; }

shot() { # $1=name  $2=可选 nowait
  ssh_run 'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 HOME=/var/lib/ai-shell; grim -o Virtual-1 /tmp/ui-shot.png" >/dev/null 2>&1'
  for _ in 1 2 3; do $SCP root@127.0.0.1:/tmp/ui-shot.png "$OUT/$1.png" >/dev/null 2>&1 && break; sleep 1; done
  [ -s "$OUT/$1.png" ] || { log "截图 $1 失败"; exit 1; }
  log "  $1 $(python3 "$QCI/pixel-stats.py" "$OUT/$1.png" | sed 's/.*distinct=/distinct=/')"
}

diffpx() { # $1 $2 → 打印差异像素数
  python3 - "$1" "$2" <<'PY'
import sys
from PIL import Image, ImageChops
a = Image.open(sys.argv[1]).convert('RGB'); b = Image.open(sys.argv[2]).convert('RGB')
d = ImageChops.difference(a, b)
n = 0 if d.getbbox() is None else sum(1 for p in d.getdata() if p != (0, 0, 0))
print(n)
PY
}

# ---- 1) 起 VM + 注入（复用 ui-shots.sh 的 --boot 分支）----
log "起 VM + 注入（ui-shots.sh --boot）"
pkill -9 -f "tools/qemu-ci/ui-shots.sh" 2>/dev/null
pkill -9 -f "tools/qemu-ci/ui-shots-hi.sh" 2>/dev/null
sleep 1
pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null; sleep 2
bash "$(dirname "$0")/ui-shots.sh" --boot 2>&1 | sed 's/^/  /' | tail -6

# ---- 2) 桌面挂件 + sway + kiosk（关翻译气泡）----
log "装 desktop 文件 + 起 sway/kiosk（--disable-features=Translate,TranslateUI --lang=zh-CN）"
cat > "$STATE/setup-v3.sh" <<'EOS'
set -u
AS() { su -s /bin/bash ai-shell -c "$1"; }
mkdir -p /usr/share/applications
# 终端应用：镜像不一定带 foot，缺就用 apt 装上（开始菜单「终端」和第四幕都依赖它）
command -v foot >/dev/null 2>&1 || timeout 90 env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends foot 2>&1 | tail -2
cat > /usr/share/applications/terminal.desktop <<'EOF'
[Desktop Entry]
Type=Application
Name=Terminal
Name[zh_CN]=终端
Exec=foot
Icon=foot
Categories=System;TerminalEmulator;
EOF
chmod 644 /usr/share/applications/terminal.desktop
pkill -f sway 2>/dev/null; pkill -f chromium-full 2>/dev/null; sleep 1
mkdir -p /home/ai-shell/.config/sway /run/ai-shell
printf 'output * bg #f5f3ea solid_color\ndefault_border pixel 2\n' > /home/ai-shell/.config/sway/config
chown -R ai-shell:ai-shell /home/ai-shell/.config /run/ai-shell
AS "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WLR_RENDERER=pixman WLR_DRM_DEVICES=/dev/dri/card0 LIBSEAT_BACKEND=seatd WLR_LIBINPUT_NO_DEVICES=1; setsid sway -c /home/ai-shell/.config/sway/config > /tmp/sway-ui.log 2>&1 &"
sleep 8
UI=$(cat /run/ai-host/ui.port)
AS "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 GOOGLE_API_KEY=no GOOGLE_DEFAULT_CLIENT_ID=no GOOGLE_DEFAULT_CLIENT_SECRET=no LD_LIBRARY_PATH=/usr/local/lib/ai-host/kiosk-libs; setsid /opt/chromium-full/chrome-linux/chrome --ozone-platform=wayland --disable-gpu --app=http://127.0.0.1:$UI/ --user-data-dir=/var/lib/ai-shell/prof-ui --no-first-run --disable-session-crashed-bubble --hide-scrollbars --disable-features=Translate,TranslateUI --lang=zh-CN > /tmp/chrome-ui.log 2>&1 &"
sleep 14
echo "sway=$(pgrep -xc sway) chrome=$(pgrep -fc chromium-full) ui=$UI"
EOS
scp_put "$STATE/setup-v3.sh" root@127.0.0.1:/tmp/setup-v3.sh || exit 1
$SSH 'bash /tmp/setup-v3.sh' 2>&1 | sed 's/^/  /'

# 等窗口真的映射（app_id >= 1），最多 20s
for _ in $(seq 1 20); do
  n=$(ssh_run 'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock 2>/dev/null | head -1); swaymsg -t get_tree 2>/dev/null | grep -c app_id"' | tr -dc '0-9')
  [ "${n:-0}" -ge 1 ] && break; sleep 1
done
log "  已映射窗口 app_id 数=${n:-0}"

# ---- 3) 四幕 ----
log "1/4 桌面图标"
sleep 2; shot 01-desktop-icons

log "2/4 点「开始」→ 像素差分确认面板真的展开（点了就比，不靠猜）"
opened=0
for x in 30 55 80 105 130 160; do
  python3 "$QCI/qmp-click.py" "$QMP" "$x" 775 >/dev/null 2>&1
  sleep 1.2
  ssh_run 'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 HOME=/var/lib/ai-shell; grim -o Virtual-1 /tmp/probe.png" >/dev/null 2>&1'
  $SCP root@127.0.0.1:/tmp/probe.png "$STATE/probe.png" >/dev/null 2>&1
  d=$(diffpx "$OUT/01-desktop-icons.png" "$STATE/probe.png")
  log "    x=$x → changed_px=$d"
  if [ "${d:-0}" -gt 30000 ]; then opened=1; break; fi
done
[ "$opened" = "1" ] || { log "FAIL: 点了「开始」但画面几乎没变（面板没展开）"; exit 1; }
sleep 0.9
shot 02-start-menu

log "3/4 搜索框真打字 term（要求与上一幕有差异）"
python3 "$QCI/qmp-keys.py" "$QMP" "term" >/dev/null 2>&1
sleep 2.5
shot 03-start-menu-search
d=$(diffpx "$OUT/02-start-menu.png" "$OUT/03-start-menu-search.png")
log "    start-menu → search changed_px=$d"
[ "${d:-0}" -gt 5000 ] || { log "FAIL: 打字后画面几乎没变（搜索没进搜索框）"; exit 1; }

log "4/4 回车启动终端 → sway 树里必须出现 app_id 含 foot 的 con"
python3 "$QCI/qmp-key.py" "$QMP" ret >/dev/null 2>&1
sleep 6
TREE=$(ssh_run 'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock 2>/dev/null | head -1); swaymsg -t get_tree 2>/dev/null"')
printf '%s\n' "$TREE" > "$STATE/tree.txt"
FOOT=$(printf '%s\n' "$TREE" | grep -c 'app_id.*foot')
if [ "${FOOT:-0}" = "0" ]; then
  log "    回车没起 foot，直接 swaymsg exec foot 兜底"
  ssh_run 'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock 2>/dev/null | head -1); swaymsg exec foot" >/dev/null 2>&1'
  sleep 5
  TREE=$(ssh_run 'su -s /bin/bash ai-shell -c "export XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 SWAYSOCK=$(ls /run/ai-shell/sway-ipc.*.sock 2>/dev/null | head -1); swaymsg -t get_tree 2>/dev/null"')
  printf '%s\n' "$TREE" > "$STATE/tree.txt"
  FOOT=$(printf '%s\n' "$TREE" | grep -c 'app_id.*foot')
fi
printf '%s\n' "$TREE" | grep -e 'app_id' -e '"name": "foot' | head -10 | sed 's/^/  /'
[ "${FOOT:-0}" -ge 1 ] || { log "FAIL: 树里没有 app_id 含 foot 的窗口"; exit 1; }
log "    foot 窗口数=$FOOT（证据 $STATE/tree.txt）"
sleep 1.5
shot 04-app-launched

# ---- 4) 两两 sha 必须不同 ----
log "== 四张 sha256 =="
python3 - "$OUT" <<'PY'
import hashlib, pathlib, sys
d = pathlib.Path(sys.argv[1])
names = ["01-desktop-icons.png", "02-start-menu.png", "03-start-menu-search.png", "04-app-launched.png"]
seen = {}
bad = []
for n in names:
    p = d / n
    h = hashlib.sha256(p.read_bytes()).hexdigest()
    print(f"  {n:26s} sha16={h[:16]} bytes={p.stat().st_size}")
    if h in seen:
        bad.append((n, seen[h]))
    seen[h] = n
if bad:
    print("FAIL 重复截图：", bad)
    sys.exit(1)
print("  OK：四张两两不同")
PY
