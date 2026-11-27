#!/usr/bin/env bash
# A1+A3 落地验证（flag 开）：注入改过的池子代码 → 用 drop-in 打开 AI_BROWSER_FINGERPRINT_STRICT=1
# → 走真实路径（new_space → 写 localStorage → evict → restore）→ 页面内采集四项断言。
#
# 用法: bash tools/qemu-ci/a1a3-verify.sh
# 产出: out/a1a3-<run-id>/（原始件）+ 该目录下的 flag-on.json（供最终合并证据用）
set -uo pipefail
source "$(dirname "$0")/lib.sh"

HOT_IMG="$IMAGES/ai-host-os-hot.img"
STATE="$WORK/run/hot"
SSH_KEY="$WORK/hot/id_ed25519"
SSH_PORT="${HOT_SSH_PORT:-2222}"
SSH="ssh -i $SSH_KEY -p $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -i $SSH_KEY -P $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
GUEST=/tmp/h2
NODE=/opt/node/bin/node
DROPIN=/etc/systemd/system/ai-browserd.service.d/99-strict-fp.conf
START=$(date +%s)
RUN_ID="a1a3-$(new_run_id)"
OUT="$OUT_DIR/$RUN_ID"
mkdir -p "$OUT"

vm_running() { [ -f "$STATE/qemu.pid" ] && kill -0 "$(cat "$STATE/qemu.pid")" 2>/dev/null; }

cleanup_flag() {
  $SSH "rm -f $DROPIN; systemctl daemon-reload; systemctl restart ai-browserd 2>/dev/null; pkill -f state-probe.py 2>/dev/null; true" >/dev/null 2>&1
}
stop_vm() {
  cleanup_flag
  if [ "${A1A3_KEEP:-0}" = "1" ]; then log "A1A3_KEEP=1，保留 VM"; return 0; fi
  bash "$QCI/hot.sh" --stop >/dev/null 2>&1
  log "hot VM 已停"
}
trap stop_vm EXIT

log "A1+A3 flag-on run=$RUN_ID 输出=$OUT"

# 0. VM + 注入（hot.sh 会 scp services/browser-pool 并重启服务）
if ! vm_running; then
  [ -f "$HOT_IMG" ] || die "缺少 hot 镜像"
  bash "$QCI/hot.sh" --restart-vm || die "hot VM 启动失败"
fi
log "注入池子代码（hot.sh）"
bash "$QCI/hot.sh" >"$OUT/hot-inject.log" 2>&1
echo "[a1a3] hot.sh rc=$? （日志 $OUT/hot-inject.log）"
tail -3 "$OUT/hot-inject.log" || true
$SSH 'systemctl is-active ai-browserd' | tr -d '\r'

# 1. 打开 strict flag
$SSH "mkdir -p $(dirname $DROPIN) && printf '[Service]\nEnvironment=AI_BROWSER_FINGERPRINT_STRICT=1\n' > $DROPIN && systemctl daemon-reload && systemctl restart ai-browserd && sleep 2; systemctl is-active ai-browserd" | tr -d '\r'
BPID=$($SSH 'pgrep -f ai-browserd.mjs | head -1' | tr -d '\r')
FLAG_SEEN=$($SSH "tr '\\0' '\\n' < /proc/$BPID/environ | grep -c '^AI_BROWSER_FINGERPRINT_STRICT=1$'" | tr -d '\r')
echo "[a1a3] ai-browserd pid=$BPID strict_env=$FLAG_SEEN"
[ "$FLAG_SEEN" = "1" ] || die "strict flag 没进到进程环境"

# 2. 受控来源站 + 探针
$SSH "rm -rf $GUEST; mkdir -p $GUEST; chmod 777 $GUEST"
$SCP -q "$REPO/tools/qemu-ci/guest/h1h3/state-probe.py" \
        "$REPO/tools/qemu-ci/guest/h1h3/a1a3-e2e.mjs" "root@127.0.0.1:$GUEST/" || die "投递失败"
$SSH "chmod -R 777 $GUEST; setsid python3 $GUEST/state-probe.py >$GUEST/probe.out 2>&1 < /dev/null & sleep 1; true"
CODE=""
for _ in $(seq 1 20); do
  CODE=$($SSH "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:18090/ok" 2>/dev/null | tr -d '\r')
  [ "$CODE" = "200" ] && break
  sleep 0.5
done
echo "[a1a3] 来源站 http=$CODE"
[ "$CODE" = "200" ] || { $SSH "cat $GUEST/probe.out" || true; die "来源站未起"; }

# 3. 跑端到端
$SSH "cd $GUEST && CDP_PORT=9334 H2_DIR=$GUEST $NODE a1a3-e2e.mjs" >"$OUT/e2e.stdout" 2>"$OUT/e2e.stderr"
E2E_RC=$?
echo "[a1a3] e2e rc=$E2E_RC"
head -c 1200 "$OUT/e2e.stdout"; echo
if [ -s "$OUT/e2e.stderr" ]; then echo '--- e2e stderr ---'; head -c 800 "$OUT/e2e.stderr"; echo; fi

# 4. 取回原始件（含导出文件与审计尾部）
$SCP -q "root@127.0.0.1:$GUEST/a1a3-raw.json" "root@127.0.0.1:$GUEST/probe.out" "$OUT/" 2>/dev/null || true
$SSH 'ls -la /var/lib/ai-host/browser/spaces/*.localstorage.json 2>/dev/null | tail -3' >"$OUT/ls-files.txt" 2>&1 || true
$SSH 'grep -E "space.localstorage|space.restored|space.fingerprint" /var/lib/ai-host/audit/events.jsonl 2>/dev/null | tail -8' >"$OUT/audit-tail.jsonl" 2>&1 || true

ELAPSED=$(( $(date +%s) - START ))
IMG_SHA=$(sha256sum "$HOT_IMG" 2>/dev/null | cut -d' ' -f1 || true)
export OUT RUN_ID IMG_SHA HOT_IMG ELAPSED E2E_RC FLAG_SEEN

python3 - <<'PY'
import datetime, json, os
out = os.environ["OUT"]
raw = {}
try:
    raw = json.load(open(os.path.join(out, "a1a3-raw.json"), encoding="utf-8"))
except Exception as e:
    raw = {"fatal": f"读不到 a1a3-raw.json: {e}"}
a = raw.get("assertions") or {}
doc = {
    "run_id": os.environ["RUN_ID"],
    "at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
    "elapsed_s": int(os.environ.get("ELAPSED", "0")),
    "image": {"path": os.environ.get("HOT_IMG"), "sha256": os.environ.get("IMG_SHA")},
    "flag": {"name": "AI_BROWSER_FINGERPRINT_STRICT", "value": "1", "seen_in_process_env": os.environ.get("FLAG_SEEN") == "1"},
    "e2e_rc": int(os.environ.get("E2E_RC", "1")),
    "assertions": a,
    "ok": raw.get("ok"),
    "steps": raw.get("steps"),
    "fatal": raw.get("fatal"),
}
json.dump(doc, open(os.path.join(out, "flag-on.json"), "w", encoding="utf-8"), ensure_ascii=False, indent=2)
print(json.dumps({"ok": doc["ok"], "assertions": {k: v for k, v in a.items() if isinstance(v, bool)}, "fatal": doc["fatal"]}, ensure_ascii=False, indent=2))
PY

log "A1+A3 flag-on 完成（${ELAPSED}s）：$OUT/flag-on.json"
