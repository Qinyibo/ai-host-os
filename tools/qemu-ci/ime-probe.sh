#!/usr/bin/env bash
# ime-probe.sh —— 中文输入法（Q3b）第三刀：写死 fcitx5 profile → 真按键打拼音 → 截图 + 回读
#
# 已定位的根因：fcitx5 启动时读 $HOME/.config/fcitx5/profile，里面只有 keyboard-us，
# 只加载 keyboard addon；pinyin 是 OnDemand 永远不被请求，退出时再把这份列表写回去。
# 所以这里**写死 profile**（DefaultIM=pinyin + keyboard-us/pinyin 两条 Items），不让它自己生成。
#
# 两枪：
#   第一枪：普通的 Chromium Wayland app 窗口
#   第二枪：带 --enable-wayland-ime（Chromium 的 Wayland text-input-v3 开关）
# 关键前提：测试窗口必须在 fcitx5 起来**之后**启动，Chromium 才会在创建时看到 input-method。
#
# 判定必须是硬证据（第一版踩过坑：bash 的 `[一-龥]` 区间把空串也判成命中，误报成功）：
#   输入框回读值里出现 CJK 字符（Python 判定）+ 截图里有候选面板。
#
# 用法: bash tools/qemu-ci/ime-probe.sh
# 产物: docs/evidence/ime-zh.png（候选面板）/ docs/evidence/ime-zh-committed.png（汉字上屏）
set -uo pipefail
source "$(dirname "$0")/lib.sh"

STAMP="$(date +%Y%m%d-%H%M%S)"
STATE="$WORK/run/ime"
OUT="${REPO}/out/ime-probe-$STAMP"
IMG="${DEMO_IMG:-$IMAGES/ai-host-os-demo.img}"
KEY="$WORK/hot/id_ed25519"
PORT="${IME_SSH_PORT:-2226}"
QMP="$STATE/qmp.sock"
mkdir -p "$STATE" "$OUT" "$REPO/docs/evidence"

SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
ssh_run() { local c="$1" o; for _ in 1 2 3; do o=$($SSH "$c" 2>&1) && { printf '%s\n' "$o"; return 0; }; sleep 1; done; printf '%s\n' "$o"; return 1; }
scp_put() { for _ in 1 2 3; do $SCP "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
scp_get() { for _ in 1 2 3; do $SCP "root@127.0.0.1:$1" "$2" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }

cleanup() {
  local rc=${1:-$?}
  trap - EXIT INT TERM
  pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null
  log "退出清理：ime VM 已停止"
  exit "$rc"
}
trap cleanup EXIT
trap 'cleanup 130' INT
trap 'cleanup 143' TERM

[ -s "$IMG" ] || die "没有 demo 镜像 $IMG"
[ -s "$KEY" ] || die "没有 ssh 私钥 $KEY"
ss -ltnH "sport = :$PORT" 2>/dev/null | grep -q . && die "ssh 端口 $PORT 被占用"
ss -ltnH "sport = :2224" 2>/dev/null | grep -q . && log "注意：2224 上有别的 VM（demo-flow）在跑，本探针用 $PORT，互不干扰"

log "启动 VM（ssh $PORT）"
rm -f "$STATE/disk.qcow2" "$QMP" "$STATE/serial.log"
cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
setsid nohup qemu-system-x86_64 \
  -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
  -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 \
  -vga none -device virtio-gpu-pci -device virtio-rng-pci \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22" -device virtio-net-pci,netdev=n0 \
  -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
  -qmp "unix:$QMP,server=on,wait=off" \
  -display none -no-reboot 9>&- >"$STATE/qemu.out" 2>&1 &
for _ in $(seq 1 180); do $SSH true 2>/dev/null && break; sleep 1; done
$SSH true 2>/dev/null || die "VM 未就绪，见 $STATE/serial.log"
log "VM 就绪"

ssh_run 'for i in $(seq 1 90); do pgrep -x sway >/dev/null 2>&1 && break; sleep 1; done; echo sway=$(pgrep -xc sway)' | sed 's/^/  /'

# ---- 工具与测试页送进 guest ----
log "上传：fcitx 配置脚本 / 测试窗口脚本 / 测试页 / CDP 脚本"
for f in ime-setup.sh ime-window.sh ime-test.html; do scp_put "$QCI/$f" "root@127.0.0.1:/tmp/$f"; done
scp_put "$QCI/cdp-eval.mjs" "root@127.0.0.1:/tmp/cdp-eval.mjs"
cat > "$OUT/focus-input.js" <<'JS'
(() => { const el = document.getElementById('ai-input'); if (!el) return 'NO_INPUT';
  el.focus(); el.value = ''; return 'focused'; })()
JS
cat > "$OUT/read-input.js" <<'JS'
(() => { const el = document.getElementById('ai-input'); return el ? (el.value || '') : 'NO_INPUT'; })()
JS
scp_put "$OUT/focus-input.js" "root@127.0.0.1:/tmp/focus-input.js"
scp_put "$OUT/read-input.js" "root@127.0.0.1:/tmp/read-input.js"
ssh_run 'chmod 755 /tmp/ime-setup.sh /tmp/ime-window.sh; cp /tmp/ime-test.html /tmp/ime.html; ls -l /tmp/ime* /tmp/cdp-eval.mjs | head -6' | sed 's/^/  /'

# ---- 1) 写死 profile + dbus + 重启 fcitx5 ----
log "1) 写死 profile → 起 session dbus → 重启 fcitx5"
SETUP=$(ssh_run 'su -s /bin/bash ai-shell -c "bash /tmp/ime-setup.sh"' | tee "$OUT/01-fcitx.txt")
echo "$SETUP" | sed 's/^/  /'
IM_NOW=$(printf '%s\n' "$SETUP" | sed -n 's/^im=//p' | head -1)
log "  fcitx5-remote -n = ${IM_NOW:-<空>}"

# ---- 2) 打拼音并回读（真按键，QMP → sway → 窗口）----
cjk_check() { # $1=value  → 0=有 CJK
  python3 - "$1" <<'PY'
import sys
v = sys.argv[1] if len(sys.argv) > 1 else ""
cjk = [c for c in v if "\u4e00" <= c <= "\u9fff"]
print(f"    回读值={v!r}  CJK={len(cjk)} 个 {''.join(cjk)}")
sys.exit(0 if cjk else 1)
PY
}

try_shot() { # $1=label $2=cdp_port $3=flag
  local label="$1" cdp="$2" flag="${3:-}"
  log "  起测试窗口：cdp=$cdp ${flag:-（无 --enable-wayland-ime）}"
  ssh_run "su -s /bin/bash ai-shell -c 'bash /tmp/ime-window.sh $cdp $flag'" | sed 's/^/    /'
  sleep 2
  ssh_run "su -s /bin/bash ai-shell -c 'export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; /opt/node/bin/node /tmp/cdp-eval.mjs $cdp /tmp/focus-input.js'" | sed 's/^/    focus: /'
  sleep 1
  python3 "$QCI/qmp-keys.py" "$QMP" "nihao" >/dev/null 2>&1
  sleep 2
  ssh_run 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' >/dev/null 2>&1
  scp_get /tmp/shot.png "$OUT/$label-before-space.png"
  python3 "$QCI/qmp-keys.py" "$QMP" " " >/dev/null 2>&1
  sleep 2
  ssh_run 'bash /usr/local/bin/ai-shot.sh >/dev/null 2>&1' >/dev/null 2>&1
  scp_get /tmp/shot.png "$OUT/$label-after-space.png"
  local val
  val=$(ssh_run "su -s /bin/bash ai-shell -c 'export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; /opt/node/bin/node /tmp/cdp-eval.mjs $cdp /tmp/read-input.js'" | tail -1)
  printf '%s' "$val" > "$OUT/$label-value.txt"
  cjk_check "$val"
}

log "2) 第一枪：普通 Wayland app 窗口打拼音"
if try_shot "02-plain" 9335; then
  log "第一枪命中：没有 --enable-wayland-ime 也能出汉字"
  cp -f "$OUT/02-plain-before-space.png" "$REPO/docs/evidence/ime-zh.png"
  cp -f "$OUT/02-plain-after-space.png"  "$REPO/docs/evidence/ime-zh-committed.png"
  log "证据：docs/evidence/ime-zh.png"
  exit 0
fi

log "3) 第二枪：--enable-wayland-ime"
if try_shot "03-waylandime" 9336 "--ime"; then
  log "第二枪命中：需要 --enable-wayland-ime"
  cp -f "$OUT/03-waylandime-before-space.png" "$REPO/docs/evidence/ime-zh.png"
  cp -f "$OUT/03-waylandime-after-space.png"  "$REPO/docs/evidence/ime-zh-committed.png"
  log "证据：docs/evidence/ime-zh.png"
  exit 0
fi

log "两枪都没出汉字；诊断在 $OUT（01-fcitx.txt 里的 im 值、fcitx5.log）"
ssh_run 'tail -30 /tmp/fcitx5.log 2>/dev/null; echo ---; env | grep -i -E "dbus|wayland|XDG" | head' | sed 's/^/  /'
exit 1
