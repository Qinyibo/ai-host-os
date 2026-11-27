#!/usr/bin/env bash
# H2 退路测量（guest 内跑）：一店一进程 —— 每个 Chromium 自带 --proxy-server 与独立 user-data-dir。
# 产出：fb-free-before.txt / fb-free-after.txt / fb-pss.json（每个实例的进程树 PSS 之和）
set -uo pipefail
DIR=/tmp/h2
CHROME=/opt/chromium/chrome-linux/headless_shell
N="${N:-4}"
PORT0=9440

[ -x "$CHROME" ] || { echo "NO_CHROME $CHROME"; exit 3; }

free -m >"$DIR/fb-free-before.txt"

pids=()
for i in $(seq 1 "$N"); do
  rm -rf "$DIR/fb$i"
  mkdir -p "$DIR/fb$i"
  chown -R ai-shell:ai-shell "$DIR/fb$i" 2>/dev/null || true
  setsid runuser -u ai-shell -- env HOME="$DIR" "$CHROME" \
    --remote-debugging-port=$((PORT0 + i)) \
    --user-data-dir="$DIR/fb$i" \
    --proxy-server="socks5://127.0.0.1:$((18100 + i))" \
    --disable-gpu --disable-dev-shm-usage \
    --headless --no-first-run \
    about:blank >"$DIR/fb$i.log" 2>&1 &
  pids+=($!)
done

ok=0
for i in $(seq 1 "$N"); do
  for _ in $(seq 1 100); do
    if curl -s --max-time 1 "http://127.0.0.1:$((PORT0 + i))/json/version" >/dev/null 2>&1; then
      ok=$((ok + 1))
      break
    fi
    sleep 0.2
  done
done
echo "INSTANCES_READY $ok/$N"
sleep 3

free -m >"$DIR/fb-free-after.txt"

python3 - "$DIR" <<'PY' >"$DIR/fb-pss.json"
import glob, json, os, sys
DIR = sys.argv[1]
groups = {}
for p in glob.glob("/proc/[0-9]*"):
    pid = os.path.basename(p)
    try:
        exe = os.readlink(p + "/exe")
        cmd = open(p + "/cmdline", "rb").read().replace(b"\0", b" ").decode("latin1")
    except Exception:
        continue
    if not exe.endswith("headless_shell"):
        continue
    grp = "other"
    for i in range(1, 17):
        if f"{DIR}/fb{i}" in cmd:
            grp = f"fb{i}"
            break
    pss = 0
    try:
        for line in open(p + "/smaps_rollup"):
            if line.startswith("Pss:"):
                pss = int(line.split()[1])
                break
    except Exception:
        pass
    g = groups.setdefault(grp, {"procs": 0, "pss_kb": 0})
    g["procs"] += 1
    g["pss_kb"] += pss
print(json.dumps({"groups": groups, "total_pss_kb": sum(v["pss_kb"] for v in groups.values())}, indent=2))
PY

echo "PSS_JSON $(tr -d '\n' <"$DIR/fb-pss.json" | cut -c1-400)"

# 清理：只杀本次测的实例（按端口匹配，避免动到产品池的 Chromium）
for i in $(seq 1 "$N"); do
  pkill -f "remote-debugging-port=$((PORT0 + i))" 2>/dev/null || true
done
sleep 1
echo "CLEANED"
