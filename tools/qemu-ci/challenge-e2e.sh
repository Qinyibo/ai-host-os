#!/usr/bin/env bash
# challenge-e2e.sh —— 自动检测人工验证 → 任务自己 request_handoff → 人接管 → 交还 → 跑完
# 脚本只负责"人"的动作（approve/takeover/handback）与观察；request_handoff 必须由
# 浏览器任务自己在检测到 challenge 后发起（审计里 challenge_detected 先出现）。
set -uo pipefail
source "$(dirname "$0")/lib.sh"
KEY="$WORK/hot/id_ed25519"
SSH_PORT="${HOT_SSH_PORT:-2222}"
SSH="ssh -i $KEY -p $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"

$SSH bash -s <<'EOF'
set -u
NODE=/opt/node/bin/node
j() { $NODE -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const v=process.argv[1].split(".").reduce((a,k)=>a&&a[k],JSON.parse(s));console.log(v===undefined||v===null?"":v)}catch(e){console.log("")}})' "$1"; }
st() { cat "/ai/tasks/$1/status" | j state; }

echo "== 0) 本地验证页 =="
mkdir -p /tmp/handoff-site
cat > /tmp/handoff-site/captcha.html <<'HTML'
<!doctype html><html><head><meta charset="utf-8"><title>订单页</title></head>
<body>
<h1>订单提交</h1>
<p>提交前请完成人工验证。</p>
<button id="verify">需要人工验证</button>
</body></html>
HTML
pkill -f 'http.server 8898' 2>/dev/null || true
(cd /tmp/handoff-site && nohup python3 -m http.server 8898 --bind 127.0.0.1 >/dev/null 2>&1 &) ; sleep 1
echo "  page=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8898/captcha.html)"

echo "== 1) 建 L2 浏览器任务（人只做 approve）=="
echo '{"label":"CHALLENGE_E2E","prompt":"提交订单","kind":"browser","scopes":["http://127.0.0.1:8898"],"ttl_s":600}' > /ai/tasks/new
new=$(cat /ai/tasks/new); tid=$(echo "$new" | j task_id); rt=$(echo "$new" | j req_id)
echo "  task=$tid state=$(st "$tid")"
echo "{\"token\":\"$rt\",\"actor\":\"human\"}" > /ai/tasks/$tid/approve
echo "  approve -> state=$(st "$tid")"

echo "== 2) AI 打开页面（浏览器任务自己跑）=="
before_audit=$(grep -c '"event":"challenge_detected"' /var/lib/ai-host/audit/events.jsonl 2>/dev/null || echo 0)
echo "{\"owner_task_id\":\"$tid\",\"url\":\"http://127.0.0.1:8898/captcha.html\"}" > /ai/browser/new_space
sleep 6
ns=$(cat /ai/browser/new_space); sid=$(echo "$ns" | j space_id)
echo "  new_space challeng=$(echo "$ns" | j challenge) space=$sid"
echo "  task state=$(st "$tid") (期望 waiting；request_handoff 由浏览器任务自己发)"
after_audit=$(grep -c '"event":"challenge_detected"' /var/lib/ai-host/audit/events.jsonl 2>/dev/null || echo 0)
echo "  challenge_detected 新增=$((after_audit-before_audit))"
grep '"event":"challenge_detected"' /var/lib/ai-host/audit/events.jsonl | tail -1

echo "== 3) 人 takeover（拿 handoff_token）=="
htok=$(cat "/ai/tasks/$tid/approval" | $NODE -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).approval?.token||"")}catch{console.log("")}})')
# handoff_token 不在 approval 里；从 state.json 读
ht=$(cat "/var/lib/ai-host/tasks/$tid/state.json" | $NODE -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).handoff_token||"")}catch{console.log("")}})')
echo "  handoff_token=${ht:0:6}…"
echo "{\"op\":\"takeover\",\"actor\":\"human\",\"token\":\"$ht\",\"tab_origin\":\"127.0.0.1\"}" > /ai/tasks/$tid/ctl
echo "  takeover -> $(cat /ai/tasks/$tid/ctl | head -c 120) state=$(st "$tid")"

echo "== 4) manual 下 AI 写入被拒 =="
echo '{"op":"pause"}' > /ai/tasks/$tid/ctl
echo "  AI pause -> $(cat /ai/tasks/$tid/ctl | head -c 130)"

echo "== 5) 人 handback → running → AI 跑完 done =="
echo "{\"op\":\"handback\",\"actor\":\"human\",\"token\":\"$ht\",\"tab_origin\":\"127.0.0.1\"}" > /ai/tasks/$tid/ctl
echo "  handback -> state=$(st "$tid")"
mkdir -p "/work/$tid/results"; echo "submitted after human verification" > "/work/$tid/results/result.txt"
echo '{"op":"complete"}' > /ai/tasks/$tid/ctl
echo "  final state=$(st "$tid") result=$(cat "/work/$tid/results/result.txt")"

echo "== 6) 审计链（challenge → handoff → manual → handback → done）=="
grep -E '"event":"(challenge_detected|challenge.handoff_requested|task\.)' /var/lib/ai-host/audit/events.jsonl | tail -8
EOF
