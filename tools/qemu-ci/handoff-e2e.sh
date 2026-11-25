#!/usr/bin/env bash
# handoff-e2e.sh —— 验证码接管端到端（guest 内跑，hot 闭环）
# 一条命令：建 L2 任务 → 打开需人工验证的本地页 → AI 请求接管 → 人 takeover
#            → manual 下 AI 被拒 → 人 handback → 继续 → done + 结果文件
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
audit_n() { grep -c '"event":"task\.' /var/lib/ai-host/audit/events.jsonl; }

echo "== 0) 本地验证页（模拟验证码）=="
mkdir -p /tmp/handoff-site
cat > /tmp/handoff-site/captcha.html <<'HTML'
<!doctype html><html><body>
<h1>订单页</h1>
<p>提交前请完成人工验证。</p>
<button id="verify">需要人工验证</button>
</body></html>
HTML
(cd /tmp/handoff-site && nohup python3 -m http.server 8899 --bind 127.0.0.1 >/dev/null 2>&1 &) ; sleep 1
echo "  page=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8899/captcha.html)"

echo "== 1) 建 L2 任务（browser）→ waiting → 人 approve → running =="
echo '{"label":"HANDOFF_E2E","prompt":"打开订单页并提交","kind":"browser","scopes":["http://127.0.0.1:8899"],"ttl_s":600}' > /ai/tasks/new
new=$(cat /ai/tasks/new); tid=$(echo "$new" | j task_id); tok=$(echo "$new" | j req_id)
echo "  task=$tid state=$(st "$tid") (期望 waiting)"
echo "{\"token\":\"$tok\",\"actor\":\"human\"}" > /ai/tasks/$tid/approve
echo "  approve -> $(cat /ai/tasks/$tid/approve | head -c 100) state=$(st "$tid")"

echo "== 2) 打开空间 + snapshot 检测人工验证 =="
echo "{\"owner_task_id\":\"$tid\",\"url\":\"http://127.0.0.1:8899/captcha.html\"}" > /ai/browser/new_space; sleep 2
sid=$(cat /ai/browser/new_space | j space_id); echo "  space=$sid"
echo '{"op":"snapshot"}' > "/ai/browser/spaces/$sid/ctl"; sleep 2
snap=$(cat "/ai/browser/spaces/$sid/snapshot")
echo "$snap" | grep -q '需要人工验证' && echo "  PASS snapshot 检测到人工验证按钮" || echo "  WARN 未检测到按钮"

echo "== 3) AI 请求接管（request_handoff，带 tab_origin）=="
echo '{"op":"request_handoff","tab_origin":"127.0.0.1","reason":"captcha"}' > /ai/tasks/$tid/ctl
rh=$(cat /ai/tasks/$tid/ctl); htok=$(echo "$rh" | j handoff_token)
echo "  request -> $(echo "$rh" | head -c 140) state=$(st "$tid") (期望 waiting)"

echo "== 4) 人 takeover（带 token + tab_origin）→ manual =="
echo "{\"op\":\"takeover\",\"actor\":\"human\",\"token\":\"$htok\",\"tab_origin\":\"127.0.0.1\"}" > /ai/tasks/$tid/ctl
echo "  takeover -> $(cat /ai/tasks/$tid/ctl | head -c 140) state=$(st "$tid") (期望 manual)"

echo "== 5) manual 态下 AI 碰浏览器/任务 → 应被拒 ==="
echo '{"op":"pause"}' > /ai/tasks/$tid/ctl
echo "  AI pause -> $(cat /ai/tasks/$tid/ctl | head -c 160)"
echo '{"op":"snapshot"}' > "/ai/browser/spaces/$sid/ctl" 2>/dev/null || echo "  (browser ctl 只读)"

echo "== 6) 人完成验证 + handback（token + tab_origin）→ running =="
echo "{\"op\":\"handback\",\"actor\":\"human\",\"token\":\"$htok\",\"tab_origin\":\"127.0.0.1\"}" > /ai/tasks/$tid/ctl
echo "  handback -> $(cat /ai/tasks/$tid/ctl | head -c 140) state=$(st "$tid") (期望 running)"

echo "== 7) 继续跑完 → done + 结果文件 =="
mkdir -p "/work/$tid/results"
echo "order submitted by AI after handoff; verified by human" > "/work/$tid/results/result.txt"
echo '{"op":"complete"}' > /ai/tasks/$tid/ctl
echo "  complete -> $(cat /ai/tasks/$tid/ctl | head -c 120) state=$(st "$tid") (期望 done)"
echo "  result=$(cat "/work/$tid/results/result.txt")"

echo "== 8) 审计摘要 =="
echo "  task.* 审计条数=$(audit_n)"
grep '"event":"task\.' /var/lib/ai-host/audit/events.jsonl | tail -6
EOF
