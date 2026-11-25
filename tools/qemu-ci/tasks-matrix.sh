#!/usr/bin/env bash
# tasks-matrix.sh —— 六态迁移矩阵单测（guest 内跑；需要 hot VM）
# 覆盖 running/paused/manual/done/cancelled 五态 × 7 动作 = 35 例；
# waiting 态在 M1 不可达（M2 approve 闸门后可达），其迁移在 M2 验收里补。
set -uo pipefail
KEY="${WORK:-/srv/ai-host-os}/hot/id_ed25519"
SSH="ssh -i $KEY -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
$SSH 'bash -s' <<'EOF'
set -u
NODE=/opt/node/bin/node
pass=0; fail=0
mk_state() { # $1=目标态；输出 task_id
  echo '{"label":"MATRIX","prompt":"matrix"}' > /ai/tasks/new
  id=$($NODE -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s).task_id))' < /ai/tasks/new)
  case "$1" in
    running) : ;;
    paused) echo '{"op":"pause"}' > "/ai/tasks/$id/ctl" ;;
    manual) echo '{"op":"takeover"}' > "/ai/tasks/$id/ctl" ;;
    done)   echo '{"op":"complete"}' > "/ai/tasks/$id/ctl" ;;
    cancelled) echo '{"op":"stop"}' > "/ai/tasks/$id/ctl" ;;
  esac
  echo "$id"
}
# 期望表：state:action=allow|deny（与 DESKTOP-UI §3 一致）
expect() {
  case "$1:$2" in
    running:pause|running:stop|running:takeover|running:complete) echo allow ;;
    paused:resume|paused:stop|paused:takeover) echo allow ;;
    manual:handback|manual:stop) echo allow ;;
    done:*|cancelled:*) echo deny ;;
    *) echo deny ;;
  esac
}
for st in running paused manual done cancelled; do
  for act in pause resume stop takeover handback complete approve; do
    id=$(mk_state "$st")
    echo "{\"op\":\"$act\"}" > "/ai/tasks/$id/ctl" 2>/dev/null
    resp=$(cat "/ai/tasks/$id/ctl" 2>/dev/null | head -c 120)
    want=$(expect "$st" "$act")
    if echo "$resp" | grep -q '"ok":true'; then got=allow; else got=deny; fi
    if [ "$got" = "$want" ]; then pass=$((pass+1)); status=PASS; else fail=$((fail+1)); status=FAIL; fi
    printf "%s %-9s --%-8s want=%s got=%s %s\n" "$status" "$st" "$act" "$want" "$got" "$(echo "$resp" | head -c 60)"
  done
done
echo "MATRIX pass=$pass fail=$fail"
[ "$fail" = "0" ] && echo "TASK_MATRIX=PASS" || echo "TASK_MATRIX=FAIL"
EOF
