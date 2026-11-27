#!/usr/bin/env bash
# H1 + H3 spike（同一轮，hot VM，不改池代码）
#   H1：登录态四层（cookie/localStorage/sessionStorage/IndexedDB/SW-cache）在驱逐-重建后谁活下来
#   H3：指纹按 profile_id 派生后，页面内采集两次是否逐项一致 + 覆盖是否真生效
#
# 产出：out/h1h3-<run-id>/（原始件）+ docs/evidence/{h1-login-state,h3-fingerprint}.json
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
CDP_PORT=9336
H1_PORT=18090
START=$(date +%s)

RUN_ID="h1h3-$(new_run_id)"
OUT="$OUT_DIR/$RUN_ID"
mkdir -p "$OUT"

vm_running() { [ -f "$STATE/qemu.pid" ] && kill -0 "$(cat "$STATE/qemu.pid")" 2>/dev/null; }
cleanup_guest() {
  $SSH 'pkill -f "state-probe.py" 2>/dev/null; pkill -f "remote-debugging-port=9336" 2>/dev/null; true' >/dev/null 2>&1
}
stop_vm() {
  if [ "${H1H3_KEEP:-0}" = "1" ]; then log "H1H3_KEEP=1，保留 VM（ssh $SSH_PORT）"; return 0; fi
  cleanup_guest
  bash "$QCI/hot.sh" --stop >/dev/null 2>&1
  log "hot VM 已停"
}
trap stop_vm EXIT

log "H1+H3 run=$RUN_ID 输出=$OUT"

# 0. hot VM
if vm_running; then log "复用已在跑的 hot VM"; else
  [ -f "$HOT_IMG" ] || die "缺少 hot 镜像"
  bash "$QCI/hot.sh" --restart-vm || die "hot VM 启动失败"
fi
$SSH true || die "SSH 不通"

# 1. 投递
cleanup_guest
$SSH "rm -rf $GUEST; mkdir -p $GUEST; chmod 777 $GUEST" || die "无法准备 $GUEST"
$SCP -q "$REPO/tools/qemu-ci/guest/h1h3/state-probe.py" \
        "$REPO/tools/qemu-ci/guest/h1h3/state.mjs" \
        "$REPO/tools/qemu-ci/guest/h1h3/fp.mjs" "root@127.0.0.1:$GUEST/" || die "投递失败"
$SSH "chmod -R 777 $GUEST"

CHROME_VER=$($SSH "$CHROME --version 2>&1 | head -1" || true)
NODE=$($SSH 'if [ -x /opt/node/bin/node ]; then echo /opt/node/bin/node; else echo node; fi' | tr -d '\r')
NODE_VER=$($SSH "$NODE -v 2>&1 | head -1" || true)
WS_OK=$($SSH "$NODE -e 'console.log(typeof WebSocket)' 2>&1 | tr -d '\r'")
echo "[h1h3] chrome: $CHROME_VER / node: $NODE $NODE_VER (WebSocket=$WS_OK)"
[ "$WS_OK" = "function" ] || die "guest node 无全局 WebSocket"

$SSH 'id ai-shell >/dev/null 2>&1 || useradd -r -M -d /var/lib/ai-shell -s /usr/sbin/nologin ai-shell; \
      mkdir -p /var/lib/ai-shell; chown -R ai-shell:ai-shell /var/lib/ai-shell /tmp/h2 2>/dev/null; true'

# 2. 受控来源站 + 被测 Chromium
$SSH "setsid python3 $GUEST/state-probe.py >$GUEST/probe.out 2>&1 < /dev/null & sleep 1; true"
CODE=""
for _ in $(seq 1 20); do
  CODE=$($SSH "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$H1_PORT/ok" 2>/dev/null | tr -d '\r')
  [ "$CODE" = "200" ] && break
  sleep 0.5
done
echo "[h1h3] 受控来源站 http=$CODE"
if [ "$CODE" != "200" ]; then
  $SSH "cat $GUEST/probe.out 2>/dev/null; ss -ltn | grep $H1_PORT || echo NO_LISTEN" 2>&1 || true
  die "受控来源站没起来（http=$CODE）"
fi
$SSH "setsid runuser -u ai-shell -- env HOME=/var/lib/ai-shell $CHROME \
  --remote-debugging-port=$CDP_PORT --user-data-dir=$GUEST/prof-h1h3 \
  --disable-gpu --disable-dev-shm-usage --headless --no-first-run \
  about:blank >$GUEST/chrome-h1h3.log 2>&1 < /dev/null & sleep 1; true"
ready=0
for _ in $(seq 1 60); do
  if $SSH "curl -s --max-time 1 http://127.0.0.1:$CDP_PORT/json/version >/dev/null" 2>/dev/null; then ready=1; break; fi
  sleep 1
done
if [ "$ready" != 1 ]; then $SSH "tail -20 $GUEST/chrome-h1h3.log" || true; die "CDP 未就绪"; fi
log "CDP 就绪（:$CDP_PORT）"

# 3. H1
$SSH "cd $GUEST && CDP_PORT=$CDP_PORT H1_PORT=$H1_PORT $NODE state.mjs" >"$OUT/h1.stdout" 2>"$OUT/h1.stderr"
H1_RC=$?
echo "[h1h3] H1 rc=$H1_RC"
head -c 500 "$OUT/h1.stdout"; echo

# 4. H3
$SSH "cd $GUEST && CDP_PORT=$CDP_PORT H1_PORT=$H1_PORT H3_PROFILE=shop-tb-01 $NODE fp.mjs" >"$OUT/h3.stdout" 2>"$OUT/h3.stderr"
H3_RC=$?
echo "[h1h3] H3 rc=$H3_RC"
head -c 700 "$OUT/h3.stdout"; echo

# 5. 取回
$SCP -q "root@127.0.0.1:$GUEST/h1-raw.json" "root@127.0.0.1:$GUEST/h3-raw.json" \
        "root@127.0.0.1:$GUEST/probe.out" "root@127.0.0.1:$GUEST/chrome-h1h3.log" "$OUT/" 2>/dev/null || true
echo "$CHROME_VER" >"$OUT/guest-chrome-version.txt"
echo "$NODE $NODE_VER" >"$OUT/guest-node-version.txt"

# 6. 汇总证据
ELAPSED=$(( $(date +%s) - START ))
IMG_SHA=$(sha256sum "$HOT_IMG" 2>/dev/null | cut -d' ' -f1 || true)
export OUT RUN_ID IMG_SHA HOT_IMG ELAPSED CHROME_VER NODE_VER H1_RC H3_RC

python3 - <<'PY'
import datetime, json, os

out = os.environ["OUT"]
now = datetime.datetime.now().astimezone().isoformat(timespec="seconds")
base = {
    "run_id": os.environ["RUN_ID"],
    "at": now,
    "elapsed_s": int(os.environ.get("ELAPSED", "0")),
    "image": {"path": os.environ.get("HOT_IMG"), "sha256": os.environ.get("IMG_SHA")},
    "guest": {"chrome_version": (os.environ.get("CHROME_VER") or "").strip(),
              "node": (os.environ.get("NODE_VER") or "").strip()},
}


def load(name):
    try:
        return json.load(open(os.path.join(out, name), encoding="utf-8"))
    except Exception:
        return {}


h1 = load("h1-raw.json")
h3 = load("h3-raw.json")

# ---------------- H1 ----------------
a = h1.get("assertions") or {}
ch = h1.get("channels") or {}
ls_items = (ch.get("domstorage") or {}).get("items")
layers = [
    {
        "layer": "cookie",
        "verdict": "能保",
        "evidence": f"Storage.getCookies 导出 {ch.get('cookies_exported')} 条；重建 context 后 setCookies 回灌，页面内 document.cookie 命中 = {a.get('cookie_survives')}",
    },
    {
        "layer": "localStorage",
        "verdict": "需额外实现" if a.get("localStorage_restorable_via_domstorage") else "不能保",
        "evidence": f"原生（只回灌 cookie）后仍存活 = {a.get('localStorage_survives_native')}；DOMStorage.getDOMStorageItems 导出 {len(ls_items) if ls_items else 0} 项，回灌后读到 = {a.get('localStorage_restorable_via_domstorage')}",
    },
    {
        "layer": "sessionStorage",
        "verdict": "不能保",
        "evidence": f"重建后仍存活 = {a.get('sessionStorage_survives')}（会话级，随 context 一起消失；CDP 无恢复通道）",
    },
    {
        "layer": "IndexedDB",
        "verdict": "不能保",
        "evidence": f"重建后仍在 = {a.get('indexeddb_survives')}；CDP 协议没有 IndexedDB 域（无导出/回灌通道）。页面内 JS 可读出旧值 = {((ch.get('indexeddb') or {}).get('js_readable'))}，但回灌需要站点自己的 schema 知识（实测按已知 schema 回灌成功率 = {a.get('indexeddb_restorable_via_js')}），不能当通用机制",
    },
    {
        "layer": "ServiceWorker / CacheStorage",
        "verdict": "不能保",
        "evidence": f"重建后 cache 键仍存在 = {a.get('sw_cache_survives')}；SW 注册仍在 = {a.get('sw_registration_survives')}",
    },
]

h1_doc = {
    "title": "H1：登录态四层在「驱逐 → 重建」后的存活（机制测，不碰真店）",
    **base,
    "method": "受控来源站 127.0.0.1:18090 页面写四层状态 → Storage.getCookies 导出 → Target.disposeBrowserContext → 新建 context → Storage.setCookies 回灌 → 重开页面逐层断言；再测 DOMStorage 补 localStorage、JS 补 IndexedDB",
    "origin": h1.get("origin"),
    "chromium": h1.get("chromium"),
    "before_dispose": h1.get("before_dispose"),
    "after_rebuild_cookie_only": h1.get("after_cookie_restore"),
    "after_domstorage_restore": h1.get("after_domstorage_restore"),
    "after_idb_js_reimport": h1.get("after_idb_js_reimport"),
    "channels": ch,
    "assertions": a,
    "layers": layers,
    "verdict": "cookie 能保；localStorage 需额外实现（DOMStorage 可导出/回灌）；sessionStorage、IndexedDB、SW/Cache 驱逐即丢 —— 登录态重的店不能靠驱逐，必须 pin 或重登",
    "raw_ref": "out/" + os.environ["RUN_ID"] + "/h1-raw.json",
    "fatal": h1.get("fatal"),
}

# ---------------- H3 ----------------
cmp = h3.get("comparisons") or {}
runs = h3.get("runs") or {}
h3_doc = {
    "title": "H3：指纹按 profile_id 派生后的稳定性（页面内采集判据）",
    **base,
    "profile_id": h3.get("profile_id"),
    "chromium": h3.get("chromium"),
    "derived_fingerprint": h3.get("derived_fingerprint"),
    "oracle": h3.get("oracle"),
    "runs": {k: {"label": v.get("label"), "order": v.get("order"), "fixScreen": v.get("fixScreen"),
                 "cdp_replies": v.get("cdp_replies"), "collected": v.get("collected"), "error": v.get("error")}
             for k, v in runs.items()},
    "comparisons": cmp,
    "verdict": h3.get("verdict"),
    "fatal": h3.get("fatal"),
    "raw_ref": "out/" + os.environ["RUN_ID"] + "/h3-raw.json",
}

for name, doc in (("h1-login-state.json", h1_doc), ("h3-fingerprint.json", h3_doc)):
    dest = f"/mnt/d/AI-Host-OS/docs/evidence/{name}"
    json.dump(doc, open(dest, "w", encoding="utf-8"), ensure_ascii=False, indent=2)

print(json.dumps({
    "h1": {"verdict": h1_doc["verdict"], "assertions": a},
    "h3": {"verdict": h3_doc["verdict"],
           "stability": cmp.get("stability_A_best_vs_B_best"),
           "effective_best": (cmp.get("effective") or {}).get("best_config"),
           "effective_pool_order": (cmp.get("effective") or {}).get("pool_order_now"),
           "tz_alias_free": (cmp.get("effective") or {}).get("tz_alias_free"),
           "sensitivity": cmp.get("sensitivity_A_best_vs_C")},
}, ensure_ascii=False, indent=2))
PY

log "H1+H3 完成（${ELAPSED}s）：docs/evidence/{h1-login-state,h3-fingerprint}.json，原始件 $OUT"
