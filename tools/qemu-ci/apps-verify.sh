#!/usr/bin/env bash
# apps-verify.sh —— 「基础应用 + 防火墙 + lavapipe」一轮验收（一台 VM、一次跑完）
#
# 验收口径（Chief 2026-11-26）：
#   1) /api/apps 能看到 foot/pcmanfm/mpv/imv/xarchiver/artcraft-launcher，分组正确
#   2) pcmanfm / mpv（真放一段视频）/ artcraft launcher 各自能打开并截图
#   3) vulkaninfo --summary 出现 lavapipe
#   4) nft list ruleset 里能看到 policy drop 和 22/8080 放行
#   5) 空闲 free -m 与启动这些应用后的峰值内存
#
#   bash tools/qemu-ci/apps-verify.sh          # 起 VM + 全流程 + 收图
#   bash tools/qemu-ci/apps-verify.sh --boot   # 只起 VM 和基础检查
set -uo pipefail
source "$(dirname "$0")/lib.sh"

STATE="$WORK/run/apps"
OUT="$REPO/docs/evidence/apps"
KEY="$WORK/hot/id_ed25519"
PORT="${APPS_SSH_PORT:-2224}"
IMG="$IMAGES/ai-host-os-demo.img"
MP4="$WORK/cache/apps/t1.mp4"
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -q -i $KEY -P$PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
QMP="$STATE/qmp.sock"
mkdir -p "$STATE" "$OUT"
FAILED=0

scp_put() { for _ in 1 2 3; do $SCP "$@" >/dev/null 2>&1 && return 0; sleep 1; done; log "scp 失败：$1"; return 1; }
ssh_run() { local c="$1" o; for _ in 1 2 3; do o=$($SSH "$c" 2>&1) && { printf '%s\n' "$o"; return 0; }; sleep 1; done; printf '%s\n' "$o"; return 1; }

# ---- 起 VM ----
if [ "${1:-}" != "--no-boot" ]; then
  pkill -f "qemu-system-x86_64.*$STATE/disk.qcow2" 2>/dev/null
  sleep 1
  [ -f "$IMG" ] || die "没有 demo 镜像 $IMG"
  rm -f "$STATE/disk.qcow2" "$STATE/qmp.sock" "$STATE/serial.log"
  cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
  qemu-img create -q -f qcow2 -F raw -b "$IMG" "$STATE/disk.qcow2"
  log "启动 VM（ssh $PORT）"
  setsid nohup qemu-system-x86_64 \
    -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
    -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
    -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 \
    -vga none -device virtio-gpu-pci -device virtio-rng-pci \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${PORT}-:22" -device virtio-net-pci,netdev=n0 \
    -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
    -qmp "unix:$QMP,server=on,wait=off" -display none -no-reboot 9>&- >"$STATE/qemu.out" 2>&1 &
  for _ in $(seq 1 240); do $SSH true 2>/dev/null && { log "VM 就绪"; break; }; sleep 1; done
  $SSH true 2>/dev/null || die "VM 未就绪，见 $STATE/serial.log"
  # 冷启时间：镜像重建后偶尔会出现 userspace 等 2 分钟的慢启（见 docs/evidence/apps/boot.txt）
  ssh_run 'systemd-analyze; systemd-analyze blame 2>/dev/null | head -6' >"$OUT/boot.txt" 2>&1
  head -2 "$OUT/boot.txt"
fi

# ---- 基础检查：防火墙 / vulkan / 应用清单 ----
log "① 防火墙 nft list ruleset"
ssh_run 'nft list ruleset' >"$OUT/nft-ruleset.txt" 2>&1
ssh_run 'echo "enabled=$(systemctl is-enabled ai-remote-nft 2>/dev/null) active=$(systemctl is-active ai-remote-nft 2>/dev/null)"; journalctl -t ai-firewall --no-pager -n 5 2>/dev/null' \
  >"$OUT/nft-service.txt" 2>&1
grep -c 'policy drop' "$OUT/nft-ruleset.txt" 2>/dev/null | sed 's/^/policy drop 链数=/'
grep -E 'tcp dport \{ 22, 8080 \}' "$OUT/nft-ruleset.txt" >/dev/null && echo "22/8080 放行: OK" || echo "22/8080 放行: MISSING"

log "①b 防火墙功能验证：443 应通、25 应被丢"
ssh_run 'curl -s -o /dev/null -m 10 -w "https443=%{http_code}\n" https://example.com; \
  timeout 6 bash -c "exec 3<>/dev/tcp/example.com/25" 2>/dev/null && echo "tcp25=OPEN(BAD)" || echo "tcp25=BLOCKED(GOOD)"' \
  >"$OUT/nft-behavior.txt" 2>&1
cat "$OUT/nft-behavior.txt"
grep -q 'tcp25=BLOCKED' "$OUT/nft-behavior.txt" && echo "  防火墙阻断 25: OK" || { echo "  防火墙阻断 25: FAIL"; FAILED=1; }

log "② vulkan（lavapipe 必须出现）"
# vulkan-tools 故意不进镜像（只用于验收），这里在 guest 临时装一次拿原始输出
ssh_run 'command -v vulkaninfo >/dev/null 2>&1 || DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends vulkan-tools >/tmp/vulkan-tools.log 2>&1; ls /usr/share/vulkan/icd.d/ 2>/dev/null; echo ---; vulkaninfo --summary 2>&1 | head -60' >"$OUT/vulkan-summary.txt" 2>&1
grep -iE 'driverName|deviceName|apiVersion' "$OUT/vulkan-summary.txt" | head -8

log "③ /api/apps（真扫 .desktop）"
ssh_run 'P=$(cat /run/ai-host/ui.port); T=$(cat /run/ai-host/ui.token); curl -s -H "X-Ai-Token: $T" "http://127.0.0.1:$P/api/apps"' >"$OUT/apps.json" 2>&1
python3 - "$OUT/apps.json" <<'PY'
import json, sys, collections
try:
    d = json.load(open(sys.argv[1]))
except Exception as e:
    print("apps.json 解析失败:", e); raise SystemExit
apps = d.get("apps", [])
print("应用总数:", len(apps))
g = collections.defaultdict(list)
for a in apps:
    g[a.get("category", "?")].append(a["name"])
for k in ("办公", "创作", "系统"):
    print(f"  {k}({len(g.get(k,[]))}): " + ", ".join(g.get(k, [])))
want = ["foot", "pcmanfm", "mpv", "imv", "xarchiver", "artcraft"]
names = " ".join(a["name"].lower() + " " + a["exec"].lower() for a in apps)
for w in want:
    print(f"  {w:10s} {'OK' if w in names else 'MISSING'}")
PY

if [ "${1:-}" = "--boot" ]; then log "只起 VM，停在这里"; exit 0; fi

# ---- 空闲内存基线 ----
log "④ 空闲内存（静置 30s 后 free -m）"
ssh_run 'sleep 30; free -m; echo ---; systemctl is-active ai-shell-kiosk ai-fused ai-browserd 2>/dev/null' \
  >"$OUT/free-idle.txt" 2>&1
grep -E '^(Mem|Swap):' "$OUT/free-idle.txt"

# ---- 测试素材：真实 H.264 MP4（没有就抓一次，带 moov 校验，坏文件不当事）----
if [ ! -s "$MP4" ]; then
  mkdir -p "$(dirname "$MP4")"
  for url in \
    "https://test-videos.co.uk/vids/bigbuckbunny/mp4/h264/360/Big_Buck_Bunny_360_10s_1MB.mp4" \
    "https://filesamples.com/samples/video/mp4/sample_640x360.mp4"; do
    if curl -fSL --retry 2 --connect-timeout 10 --max-time 90 -o "$MP4.part" "$url" 2>/dev/null &&
       grep -q moov "$MP4.part"; then
      mv "$MP4.part" "$MP4"; break
    fi
    rm -f "$MP4.part"
  done
fi
if [ -s "$MP4" ]; then scp_put "$MP4" root@127.0.0.1:/tmp/sample.mp4; else log "警告：没有 $MP4，mpv 这步会失败"; FAILED=1; fi

shot() { # shot <名字> —— 抓图 + 走唯一判据 pixel-stats.py（distinct<=2 或 top>95% 判失败）
  local line d t
  # 先删掉 guest 里上一张，避免 grim 失败时把旧图当新证据（踩过：imv-fit 抓到的是上一轮的图）
  ssh_run 'rm -f /tmp/shot.png' >/dev/null 2>&1
  ssh_run 'bash /usr/local/bin/ai-shot.sh' >/dev/null 2>&1
  ssh_run 'ls -l /tmp/shot.png 2>&1' >/dev/null 2>&1
  scp_put root@127.0.0.1:/tmp/shot.png "$OUT/$1.png"
  if [ ! -s "$OUT/$1.png" ]; then
    echo "  FAIL: grim 没有产出（$1）"; FAILED=1; return 1
  fi
  line=$(python3 "$QCI/pixel-stats.py" "$OUT/$1.png" 2>/dev/null)
  printf '%s\n' "$line"
  d=$(printf '%s' "$line" | sed -n 's/.* distinct= *\([0-9]*\).*/\1/p')
  t=$(printf '%s' "$line" | sed -n 's/.* top= *\([0-9.]*\)%.*/\1/p')
  awk -v d="${d:-0}" -v t="${t:-100}" 'BEGIN{ if (d+0 <= 2 || t+0 > 95) { print "  FAIL: 空白/纯色"; exit 1 } print "  OK: 非空白" }' \
    || FAILED=1
}

launch() { # launch <desktop id>
  ssh_run "P=\$(cat /run/ai-host/ui.port); T=\$(cat /run/ai-host/ui.token); \
    curl -s -X POST -H \"X-Ai-Token: \$T\" -H 'Content-Type: application/json' \
    -d '{\"id\":\"$1\"}' \"http://127.0.0.1:\$P/api/launch\""
}

# ---- ⑤ pcmanfm ----
log "⑤ pcmanfm（文件管理器）"
launch pcmanfm.desktop
sleep 6
shot pcmanfm
ssh_run 'pgrep -a pcmanfm | head -3' >"$OUT/pcmanfm-proc.txt" 2>&1
cat "$OUT/pcmanfm-proc.txt"

# ---- ⑥ mpv 真放一段视频（真实 H.264 MP4，moov 校验过；loop 保证截得到画面）----
log "⑥ mpv 播放 /tmp/sample.mp4（--vo=wlshm：本机没有 GPU，wlshm 是 Wayland 软件上屏路径）"
ssh_run 'su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; \
  setsid mpv --no-audio --vo=wlshm --loop-file=inf /tmp/sample.mp4 >/tmp/mpv.log 2>&1 < /dev/null &" ; sleep 8; pgrep -a mpv | head -3; grep -iE "Playing|Video:|error|fail" /tmp/mpv.log | head -8' \
  >"$OUT/mpv-proc.txt" 2>&1
cat "$OUT/mpv-proc.txt"
# mpv 真在放才算过：进程在 + 日志里没有 "Failed to recognize file format"
if grep -q 'mpv ' "$OUT/mpv-proc.txt" && ! grep -q 'Failed to recognize file format' "$OUT/mpv-proc.txt"; then  echo "  OK: mpv 正在解码播放"
else
  echo "  FAIL: mpv 没打开文件"; FAILED=1
fi
sleep 2
shot mpv

# ---- ⑦ imv 打开一张真图片 ----
log "⑦ imv 打开一张真图片（用本轮 pcmanfm 截图当素材）"
scp_put "$OUT/pcmanfm.png" root@127.0.0.1:/tmp/pic.png
ssh_run 'ls -l /tmp/pic.png; su -s /bin/bash ai-shell -c "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1 LIBGL_ALWAYS_SOFTWARE=1; \
  setsid /usr/libexec/imv/imv -s fit /tmp/pic.png >/tmp/imv.log 2>&1 < /dev/null &" ; sleep 6; pgrep -a imv | head -3; tail -5 /tmp/imv.log' \
  >"$OUT/imv-proc.txt" 2>&1
cat "$OUT/imv-proc.txt"
sleep 2
shot imv

# ---- ⑧ artcraft launcher ----
log "⑧ artcraft launcher（只要求打开并列出应用）"
launch ai.storyteller.artcraft-launcher.desktop
sleep 15
shot artcraft
ssh_run 'pgrep -a artcraft | head -3' >"$OUT/artcraft-proc.txt" 2>&1
cat "$OUT/artcraft-proc.txt"

# ---- ⑨ 内存：空闲 vs 全部应用同开 ----
log "⑨ 峰值内存（应用同开，每 2s 采 free -m 取最大 used）"
ssh_run 'for i in $(seq 1 10); do free -m | awk "/^Mem:/{print \$3}"; sleep 2; done | sort -n | tail -1' >"$OUT/free-peak-used.txt" 2>&1
echo "峰值 used(MB)=$(cat "$OUT/free-peak-used.txt")"
ssh_run 'free -m; echo ---; ps -eo rss=,args=' >"$OUT/ps-peak.txt" 2>&1
python3 - "$OUT/ps-peak.txt" <<'PY'
import sys, collections
pat = {"pcmanfm": "pcmanfm", "mpv": "mpv ", "artcraft-launcher": "artcraft-launcher",
       "imv": "imv-wayland"}
sums = collections.Counter()
for line in open(sys.argv[1]):
    line = line.rstrip("\n")
    p = line.strip().split(None, 1)
    if len(p) != 2 or not p[0].isdigit():
        continue
    rss, args = int(p[0]), p[1]
    for k, needle in pat.items():
        if needle in args:
            sums[k] += rss
print("各应用 RSS 合计（MB）:")
for k in pat:
    print(f"  {k:20s} {sums[k]//1024}")
PY

log "产物: $OUT"
ls -1 "$OUT"
[ "$FAILED" = "0" ] || { log "有截图/grep 断言失败（FAILED=1）"; exit 1; }
exit 0
