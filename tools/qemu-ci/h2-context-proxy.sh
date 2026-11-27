#!/usr/bin/env bash
# H2 spike：Target.createBrowserContext({proxyServer}) 是否可用、是否真按 context 生效、是否 fail-closed；
# 不支持/不生效则退路测「一店一进程」。只跑 hot VM，不改浏览器池代码。
#
# 用法:
#   bash tools/qemu-ci/h2-context-proxy.sh            # 起 hot VM → 测 → 停 VM → 写证据
#   H2_KEEP=1 bash tools/qemu-ci/h2-context-proxy.sh # 跑完保留 VM
#
# 产出：out/h2-<run-id>/（原始 json/log）+ docs/evidence/h2-context-proxy.json
set -uo pipefail
source "$(dirname "$0")/lib.sh"

HOT_IMG="$IMAGES/ai-host-os-hot.img"
STATE="$WORK/run/hot"
SSH_KEY="$WORK/hot/id_ed25519"
SSH_PORT="${HOT_SSH_PORT:-2222}"
SSH="ssh -i $SSH_KEY -p $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -i $SSH_KEY -P $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
GUEST=/tmp/h2
CHROME=/opt/chromium/chrome-linux/headless_shell
PORT_P=9333      # 实例 P：无全局代理，用 CDP 的 per-context proxyServer
PORT_G=9335      # 实例 G：进程级 --proxy-server（对照 + 退路）
PROXY_URL="socks5://127.0.0.1:18080"
START=$(date +%s)

RUN_ID="h2-$(new_run_id)"
OUT="$OUT_DIR/$RUN_ID"
mkdir -p "$OUT"

vm_running() { [ -f "$STATE/qemu.pid" ] && kill -0 "$(cat "$STATE/qemu.pid")" 2>/dev/null; }

cleanup_guest() {
  $SSH 'kill $(cat /tmp/h2/proxy.pid) 2>/dev/null; pkill -f "remote-debugging-port=933" 2>/dev/null; pkill -f "remote-debugging-port=944" 2>/dev/null; true' >/dev/null 2>&1
}
stop_vm() {
  if [ "${H2_KEEP:-0}" = "1" ]; then
    log "H2_KEEP=1，保留 VM（ssh $SSH_PORT）"
    return 0
  fi
  cleanup_guest
  bash "$QCI/hot.sh" --stop >/dev/null 2>&1
  log "hot VM 已停"
}
trap stop_vm EXIT

log "H2 run=$RUN_ID 输出=$OUT"
echo "[h2] proxy_url=$PROXY_URL"

# ---------- 0. hot VM ----------
if vm_running; then
  log "复用已在跑的 hot VM"
else
  [ -f "$HOT_IMG" ] || die "缺少 hot 镜像：HOT=1 bash build-image.sh --hot"
  log "启动 hot VM（只起 VM，不做注入/冒烟）"
  bash "$QCI/hot.sh" --restart-vm || die "hot VM 启动失败"
fi
$SSH true || die "SSH 不通（端口 $SSH_PORT）"

# ---------- 1. 投递探针 ----------
cleanup_guest
$SSH "rm -rf $GUEST; mkdir -p $GUEST; chmod 777 $GUEST" || die "无法准备 $GUEST"
$SCP -q "$REPO/tools/qemu-ci/guest/h2/probe-proxy.py" \
        "$REPO/tools/qemu-ci/guest/h2/h2.mjs" \
        "$REPO/tools/qemu-ci/guest/h2/fallback.sh" "root@127.0.0.1:$GUEST/" || die "投递探针失败"
$SSH "chmod +x $GUEST/*.sh $GUEST/*.py; chmod -R 777 $GUEST"

CHROME_VER=$($SSH "$CHROME --version 2>&1 | head -1" || true)
# 产品单元用的是 /opt/node/bin/node（v24，有全局 WebSocket）；distro 的 /usr/bin/node 是 v18，没有
NODE=$($SSH 'if [ -x /opt/node/bin/node ]; then echo /opt/node/bin/node; else echo node; fi' | tr -d '\r')
NODE_VER=$($SSH "$NODE -v 2>&1 | head -1" || true)
WS_OK=$($SSH "$NODE -e 'console.log(typeof WebSocket)' 2>&1 | tr -d '\r'")
echo "[h2] guest chrome: $CHROME_VER"
echo "[h2] guest node:   $NODE $NODE_VER (WebSocket=$WS_OK)"
echo "$CHROME_VER" >"$OUT/guest-chrome-version.txt"
echo "$NODE $NODE_VER WebSocket=$WS_OK" >"$OUT/guest-node-version.txt"
[ "$WS_OK" = "function" ] || die "guest node 没有全局 WebSocket（需要 /opt/node/bin/node v21+）"

# 只起 VM 时 ai-shell 不存在（hot.sh 注入阶段才建）；这里按产品同样的方式补上
$SSH 'id ai-shell >/dev/null 2>&1 || useradd -r -M -d /var/lib/ai-shell -s /usr/sbin/nologin ai-shell; \
      mkdir -p /var/lib/ai-shell; chown -R ai-shell:ai-shell /var/lib/ai-shell /tmp/h2 2>/dev/null; id ai-shell'

# ---------- 2. 记账代理 + 两个被测实例 ----------
$SSH "setsid python3 $GUEST/probe-proxy.py >$GUEST/proxy.out 2>&1 < /dev/null & sleep 1; ss -ltn | grep -E '18080|18081' | head -4" \
  || die "记账代理没起来"

# 实例 P：无全局代理（CDP per-context 用）
$SSH "setsid runuser -u ai-shell -- env HOME=/var/lib/ai-shell $CHROME \
  --remote-debugging-port=$PORT_P --user-data-dir=$GUEST/prof-p \
  --disable-gpu --disable-dev-shm-usage --headless --no-first-run \
  about:blank >$GUEST/chrome-p.log 2>&1 < /dev/null & sleep 1; true"
# 实例 G：进程级 --proxy-server（对照自证 + 退路形态）
$SSH "setsid runuser -u ai-shell -- env HOME=/var/lib/ai-shell $CHROME \
  --remote-debugging-port=$PORT_G --user-data-dir=$GUEST/prof-g \
  --proxy-server=$PROXY_URL \
  --disable-gpu --disable-dev-shm-usage --headless --no-first-run \
  about:blank >$GUEST/chrome-g.log 2>&1 < /dev/null & sleep 1; true"

for pair in "P:$PORT_P" "G:$PORT_G"; do
  name=${pair%%:*}; port=${pair##*:}
  ready=0
  for _ in $(seq 1 60); do
    if $SSH "curl -s --max-time 1 http://127.0.0.1:$port/json/version >/dev/null" 2>/dev/null; then ready=1; break; fi
    sleep 1
  done
  if [ "$ready" != 1 ]; then
    $SSH "tail -20 $GUEST/chrome-${name,,}.log" 2>&1 || true
    die "实例 $name(CDP :$port) 未就绪"
  fi
done
log "两个被测实例 CDP 就绪（P:$PORT_P / G:$PORT_G）"

# ---------- 3. phase1：per-context 支持性 + A/B 交叉验证（实例 P）----------
CDP_PORT=$PORT_P $SSH "cd $GUEST && CDP_PORT=$PORT_P $NODE h2.mjs phase1" >"$OUT/phase1.stdout" 2>"$OUT/phase1.stderr"
echo "[h2] phase1 rc=$?"
SUPPORTED=$(python3 -c "import json;d=json.load(open('$OUT/phase1.stdout'));print('1' if d.get('supported') else '0')" 2>/dev/null || echo 0)
ROUTING=$(python3 -c "import json;d=json.load(open('$OUT/phase1.stdout'));print('1' if d.get('routing_proven') else '0')" 2>/dev/null || echo 0)
log "proxyServer 被接受=$SUPPORTED，按 context 生效=$ROUTING"

# ---------- 4. probe-global：探针自证（实例 G，进程级代理）----------
CDP_PORT=$PORT_G $SSH "cd $GUEST && CDP_PORT=$PORT_G $NODE h2.mjs probe-global" >"$OUT/probe-global.stdout" 2>"$OUT/probe-global.stderr"
PROBE_OK=$(python3 -c "import json;d=json.load(open('$OUT/probe-global.stdout'));print('1' if d.get('probe_chain_ok') else '0')" 2>/dev/null || echo 0)
log "探针自证（进程级 --proxy-server 打开 h2-probe-g.test）= $PROBE_OK"

# ---------- 5. 杀代理 → phase2 ----------
$SSH "kill \$(cat $GUEST/proxy.pid) 2>/dev/null; sleep 1; true"
$SSH "(ss -ltn | grep -q 18080 && echo PORT_STILL_OPEN || echo PORT_CLOSED)" >"$OUT/proxy-killed.txt"
cat "$OUT/proxy-killed.txt"

# 实例 G：进程级代理必须失败（不许静默直连）
CDP_PORT=$PORT_G $SSH "cd $GUEST && CDP_PORT=$PORT_G $NODE h2.mjs phase2-g" >"$OUT/phase2-g.stdout" 2>"$OUT/phase2-g.stderr"
PROC_FC=$(python3 -c "import json;d=json.load(open('$OUT/phase2-g.stdout'));print('1' if d.get('failed_as_expected') else '0')" 2>/dev/null || echo 0)
# 实例 P：对照 context 必须能开（证明网络没问题），带代理 context 必须打不开
CDP_PORT=$PORT_P $SSH "cd $GUEST && CDP_PORT=$PORT_P $NODE h2.mjs phase2-p" >"$OUT/phase2-p.stdout" 2>"$OUT/phase2-p.stderr"
log "进程级代理 fail-closed=$PROC_FC"

# ---------- 6. 退路：一店一进程（4 实例）内存 —— 仅在 per-context 不可用时才测 ----------
FALLBACK_RAN=0
if [ "$SUPPORTED" != "1" ] || [ "$ROUTING" != "1" ]; then
  cleanup_guest
  sleep 2
  $SSH "bash $GUEST/fallback.sh" >"$OUT/fallback.stdout" 2>&1
  FALLBACK_RAN=1
  grep -E 'INSTANCES_READY|PSS_JSON|CLEANED' "$OUT/fallback.stdout" | head -5
else
  log "per-context 出口可用 → 不测一店一进程退路（仅记录结论）"
fi

# ---------- 7. 取回原始件 ----------
$SCP -q "root@127.0.0.1:$GUEST/phase1.json" "root@127.0.0.1:$GUEST/probe-global.json" \
        "root@127.0.0.1:$GUEST/phase2-g.json" "root@127.0.0.1:$GUEST/phase2-p.json" \
        "root@127.0.0.1:$GUEST/proxy.log" "root@127.0.0.1:$GUEST/chrome-p.log" \
        "root@127.0.0.1:$GUEST/chrome-g.log" "root@127.0.0.1:$GUEST/fb-free-before.txt" \
        "root@127.0.0.1:$GUEST/fb-free-after.txt" "root@127.0.0.1:$GUEST/fb-pss.json" "$OUT/" 2>/dev/null || true

# ---------- 8. 汇总证据 ----------
ELAPSED=$(( $(date +%s) - START ))
IMG_SHA=$(sha256sum "$HOT_IMG" 2>/dev/null | cut -d' ' -f1 || true)
export OUT RUN_ID IMG_SHA HOT_IMG ELAPSED PROXY_URL SUPPORTED ROUTING PROBE_OK PROC_FC FALLBACK_RAN CHROME_VER NODE_VER

python3 - <<'PY'
import datetime, json, os

out = os.environ["OUT"]
supported = os.environ.get("SUPPORTED") == "1"
routing = os.environ.get("ROUTING") == "1"
probe_ok = os.environ.get("PROBE_OK") == "1"
proc_fc = os.environ.get("PROC_FC") == "1"


def load(name):
    try:
        return json.load(open(os.path.join(out, name)))
    except Exception:
        return {}


p1 = load("phase1.stdout")
pg = load("probe-global.stdout")
p2g = load("phase2-g.stdout")
p2p = load("phase2-p.stdout")

hits = {}
try:
    for line in open(os.path.join(out, "proxy.log"), errors="replace"):
        for host in ("h2-probe-a.test", "h2-probe-b.test", "h2-probe-g.test", "example.com"):
            if host in line:
                hits[host] = hits.get(host, 0) + 1
except Exception:
    pass


def used(name):
    try:
        for line in open(os.path.join(out, name)):
            if line.startswith("Mem:"):
                return int(line.split()[2])
    except Exception:
        pass
    return None


before, after = used("fb-free-before.txt"), used("fb-free-after.txt")
pss = load("fb-pss.json")
total_pss_kb = pss.get("total_pss_kb", 0) or 0
per_inst_pss = round(total_pss_kb / 1024 / 4, 1) if total_pss_kb else None
delta = (after - before) if (before is not None and after is not None) else None
per_inst_delta = round(delta / 4, 1) if delta is not None else None
base = per_inst_delta or per_inst_pss
scenarios = {}
if base:
    for label, total, reserve in (("4gb", 3910, 773), ("16gb", 16384, 773)):
        avail = total - reserve
        for kind, page in (("blank", 0), ("light_page", 17), ("heavy_page", 300)):
            scenarios[f"{label}_{kind}"] = int(avail // (base + page))

fallback = {
    "label": "外推非实测（4 实例 about:blank 实测成本 × 简单外推）",
    "instances": 4,
    "free_m_used_before_mb": before,
    "free_m_used_after_mb": after,
    "per_instance_delta_mb": per_inst_delta,
    "per_instance_pss_mb": per_inst_pss,
    "per_process_groups": pss.get("groups"),
    "capacity_scenarios": scenarios,
    "reserve_mb": {"idle_system": 273, "dsh_peak": 330, "shell": 170},
    "caveat": "容量是按 about:blank 单进程成本外推；真实店铺页每实例再加 15–300MB，重站点取保守侧。",
}

per_ctx_fail_closed = {
    "control_network_ok": p2p.get("control_network_ok"),
    "proxied_context_loaded_after_proxy_death": p2p.get("proxied_context_loaded"),
    "silent_direct_fallback": p2p.get("silent_direct_fallback"),
    "evidence_control": p2p.get("step_control"),
    "evidence_proxied": p2p.get("step_proxied"),
    "conclusion": "PASS" if p2p.get("fail_closed") else ("FAIL_SILENT_FALLBACK" if p2p.get("silent_direct_fallback") else "FAIL_OR_INCONCLUSIVE"),
}

process_level = {
    "launch_arg": f"--proxy-server={os.environ.get('PROXY_URL')}",
    "probe_chain_ok": probe_ok,
    "probe_step": (pg.get("step") or {}),
    "fail_closed_after_proxy_death": proc_fc,
    "silent_direct_fallback": p2g.get("silent_direct_fallback"),
    "evidence": (p2g.get("step") or {}),
}

if supported and routing and per_ctx_fail_closed["conclusion"] == "PASS":
    verdict = "通：per-context 出口代理可用且 fail-closed"
elif supported and routing:
    verdict = "不通：proxyServer 生效但代理挂掉后会静默回落直连"
elif probe_ok and proc_fc and base:
    verdict = "通但只在一店一进程下：Context 级 proxyServer 未生效，退路每店 +1 个 Chromium 进程"
else:
    verdict = "不通：无法建立可验证的出口隔离"

doc = {
    "title": "H2 spike：per-context 出口代理（Target.createBrowserContext.proxyServer）与 fail-closed",
    "run_id": os.environ["RUN_ID"],
    "at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
    "elapsed_s": int(os.environ.get("ELAPSED", "0")),
    "image": {"path": os.environ.get("HOT_IMG"), "sha256": os.environ.get("IMG_SHA")},
    "proxy_protocol": os.environ.get("PROXY_URL"),
    "guest": {
        "chrome_version": (os.environ.get("CHROME_VER") or "").strip(),
        "node": (os.environ.get("NODE_VER") or "").strip(),
        "cdp_browser": p1.get("chromium"),
    },
    "per_context_proxy": {
        "proxyServer_accepted": supported,
        "create_with_proxy": p1.get("steps", {}).get("create_with_proxy"),
        "create_control": p1.get("steps", {}).get("create_control"),
        "routing_proven": routing,
        "a_proxied_ok": (p1.get("crosscheck") or {}).get("a_proxied_ok"),
        "b_proxied_ok": (p1.get("crosscheck") or {}).get("b_proxied_ok"),
        "a_error": (p1.get("crosscheck") or {}).get("a_error"),
        "b_error": (p1.get("crosscheck") or {}).get("b_error"),
        "proxy_log_hits": hits,
        "note": "A 用不可解析域名 h2-probe-a.test（只有代理能到本地固定内容源）；B 同源对照直连必 DNS 失败。A 命中且 B 不命中才证明 per-context 而非全局。proxy_log_hits 里没有 h2-probe-a.test 即请求从未到达代理。",
        "fail_closed": per_ctx_fail_closed,
    },
    "probe_self_check": {
        "why": "先用进程级 --proxy-server 证明「记账代理 + 固定内容源 + 探针域名」这条链路本身通，否则 per-context 的负结果可能是探针自己坏了。",
        "probe_chain_ok": probe_ok,
        "step": process_level["probe_step"],
    },
    "process_level_proxy": process_level,
    "fallback_one_process_per_store": fallback if base else None,
    "verdict": verdict,
    "artifacts": {
        "dir": f"out/{os.environ['RUN_ID']}",
        "files": sorted(os.listdir(out)),
    },
}

dest = "/mnt/d/AI-Host-OS/docs/evidence/h2-context-proxy.json"
os.makedirs(os.path.dirname(dest), exist_ok=True)
json.dump(doc, open(dest, "w"), ensure_ascii=False, indent=2)
print(json.dumps({
    "verdict": verdict,
    "per_context": {"accepted": supported, "routing_proven": routing, "fail_closed": per_ctx_fail_closed["conclusion"]},
    "probe_self_check": probe_ok,
    "process_level_fail_closed": proc_fc,
    "per_instance_mb": base,
    "capacity": scenarios,
    "dest": dest,
}, ensure_ascii=False, indent=2))
PY

log "H2 完成（${ELAPSED}s）：证据 docs/evidence/h2-context-proxy.json，原始件 $OUT"
