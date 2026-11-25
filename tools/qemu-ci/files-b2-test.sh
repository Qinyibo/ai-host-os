#!/usr/bin/env bash
# files-b2-test.sh —— B2 三项验收（走 hot VM，L1，不跑全量 CI）
#
#   1) 反扫盘：造一次大遍历 → 15s 内 audit 出现 walk_detected 且 io.max 被限
#   2) 10 万文件：索引查询 200 次，报 p50/p95/max（判据 p95 ≤50ms，不改判据）
#   3) 夜间对账：手动跑 ai-workspaced-reconcile.service，单次 ≤30s，看审计
#
# 用法: bash tools/qemu-ci/files-b2-test.sh [--files 100000] [--queries 200]
set -uo pipefail
source "$(dirname "$0")/lib.sh"

FILES="${FILES:-100000}"
QUERIES="${QUERIES:-200}"
KEY="$WORK/hot/id_ed25519"
SSH_PORT="${HOT_SSH_PORT:-2222}"
SSH="ssh -i $KEY -p $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
OUT="$LOGS/files-b2.json"

$SSH true 2>/dev/null || die "hot VM 未运行，先 bash tools/qemu-ci/hot.sh"

echo "== 0) 放宽 /work 配额（压测用 drop-in，默认仍是 2000 inode）=="
$SSH 'mkdir -p /etc/systemd/system/ai-fused.service.d && \
  printf "[Service]\nEnvironment=AI_WORK_MAX_INODES=200000\nEnvironment=AI_WORK_MAX_BYTES=2147483648\n" \
    > /etc/systemd/system/ai-fused.service.d/bench.conf && \
  systemctl daemon-reload && systemctl restart ai-fused && sleep 1 && systemctl is-active ai-fused'

echo "== 1) 造 $FILES 个 0 字节小文件（/work/t900/bench）=="
t0=$(date +%s)
$SSH "/opt/node/bin/node -e '
const fs=require(\"fs\");
const N=Number(process.env.N||'$FILES');
const base=\"/work/t900/bench\";
fs.mkdirSync(base,{recursive:true});
const per=Math.max(1,Math.round(N/100));
let made=0;
for(let d=0; d<100 && made<N; d++){
  const dir=base+\"/d\"+d; fs.mkdirSync(dir,{recursive:true});
  for(let i=0;i<per && made<N;i++){ fs.writeFileSync(dir+\"/f\"+i+\".dat\",\"\"); made++; }
}
console.log(\"created\", made);
'"
t1=$(date +%s)
echo "创建耗时 $((t1-t0))s"

echo "== 2) 等索引追平（index_lag_s=0 且 files≥$FILES）=="
for _ in $(seq 1 120); do
  s=$($SSH 'cat /ai/files/stats' 2>/dev/null)
  n=$(echo "$s" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("files",0))' 2>/dev/null || echo 0)
  lag=$(echo "$s" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("index_lag_s",99))' 2>/dev/null || echo 99)
  [ "$n" -ge "$((FILES*95/100))" ] && [ "$lag" = "0" ] && break
  sleep 1
done
echo "STATS $(echo "$s" | tr -d '\n' | cut -c1-240)"

echo "== 3) 10 万文件查询基准（$QUERIES 次，走 /ai/files/query 真实路径）=="
bench=$($SSH "/opt/node/bin/node -e '
const fs=require(\"fs\");
const N=Number(process.env.N||'$QUERIES');
const times=[]; let errs=0;
for(let i=0;i<N;i++){
  const q = i%3===0 ? {path_prefix:\"/work/t900/bench/\", name_glob:\"f5*.dat\", limit:50}
          : i%3===1 ? {path_prefix:\"/work/t900/bench/\", limit:50, order:\"mtime:desc\"}
                    : {path_prefix:\"/work/t900/bench/\", kind:\"file\", min_size:0, limit:100};
  const t0=process.hrtime.bigint();
  try{
    fs.writeFileSync(\"/ai/files/query\", JSON.stringify(q));
    const out=JSON.parse(fs.readFileSync(\"/ai/files/query\",\"utf8\"));
    if(!Array.isArray(out.items)) errs++;
  }catch(e){ errs++; }
  times.push(Number(process.hrtime.bigint()-t0)/1e6);
}
times.sort((a,b)=>a-b);
const q=(p)=>Number(times[Math.min(times.length-1, Math.floor(p*times.length))].toFixed(2));
console.log(JSON.stringify({n:times.length,p50:q(0.5),p95:q(0.95),p99:q(0.99),max:Number(times[times.length-1].toFixed(2)),errors:errs}));
'")
echo "QUERY_BENCH $bench"

echo "== 4) 反扫盘：大遍历（先把限流复位并等过去重窗口，再逐文件 stat）=="
$SSH 'echo "253:0 rbps=max wbps=max" > /sys/fs/cgroup/ai.slice/ai-core.slice/io.max 2>/dev/null; true'
sleep 35   # 检测器 30s 去重窗口：确保上一次（建文件时）的 walk 不会被复用
mark=$(date +%s)
# find 本身走 getdents 不一定触发 FUSE getattr，所以逐文件 stat —— 这正是 AI 扫盘的形态
$SSH 'systemd-run --scope --slice=ai-core.slice --quiet /bin/sh -c "find /work -type f -print0 | xargs -0 -n 2000 stat -c %n > /dev/null 2>&1"' >/dev/null 2>&1
detected=0
hit=""
for _ in $(seq 1 15); do
  hit=$($SSH "python3 - <<'PY'
import json
mark=$mark
for line in open('/var/lib/ai-host/audit/events.jsonl'):
    try: d=json.loads(line)
    except: continue
    if d.get('event')=='walk_detected' and d.get('ts',0)>=mark:
        print(json.dumps(d)); break
PY" 2>/dev/null)
  [ -n "$hit" ] && { detected=1; break; }
  sleep 1
done
iomax=$($SSH 'cat /sys/fs/cgroup/ai.slice/ai-core.slice/io.max' 2>/dev/null | tr -d '\n')
echo "WALK_DETECTED=$detected"
echo "WALK_AUDIT ${hit:-none}"
echo "IO_MAX [$iomax]"

echo "== 5) 夜间增量对账（手动跑一次）=="
recon=$($SSH 'systemctl start ai-workspaced-reconcile.service; sleep 1; systemctl show -p Result --value ai-workspaced-reconcile.service; journalctl -u ai-workspaced-reconcile --since "-2 min" --no-pager -o cat | tail -3' 2>&1)
echo "RECONCILE $recon"

echo "== 6) 收尾：撤掉压测 drop-in =="
$SSH 'rm -f /etc/systemd/system/ai-fused.service.d/bench.conf; systemctl daemon-reload; systemctl restart ai-fused; sleep 1; systemctl is-active ai-fused' >/dev/null

cat >"$OUT" <<EOF
{"files": $FILES, "queries": $QUERIES, "walk_detected": $detected,
 "walk_audit": $(echo "${hit:-null}" | python3 -c 'import sys;s=sys.stdin.read().strip();print(s if s.startswith("{") else "null")' 2>/dev/null || echo null),
 "io_max": "$iomax", "query_bench": $bench, "create_secs": $((t1-t0))}
EOF
echo
echo "EVIDENCE $OUT"
