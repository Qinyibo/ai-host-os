#!/usr/bin/env bash
# hot.sh —— 热注入循环：常驻 VM + rsync 改动 + 重启服务 + 冒烟断言（目标 ≤90 秒/轮）
#
# 用法:
#   bash hot.sh            # 起 VM（若没跑）+ 注入 + 冒烟，打印耗时
#   bash hot.sh --stop     # 停掉常驻 VM
#   bash hot.sh --restart-vm
#
# 只走 hot 镜像（ai-host-os-hot.img），不碰 CI 镜像，不跑全量 CI。
set -uo pipefail
source "$(dirname "$0")/lib.sh"

HOT_IMG="$IMAGES/ai-host-os-hot.img"
STATE="$WORK/run/hot"
SSH_KEY="$WORK/hot/id_ed25519"
SSH_PORT="${HOT_SSH_PORT:-2222}"
SSH="ssh -i $SSH_KEY -p $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR root@127.0.0.1"
SCP="scp -i $SSH_KEY -P $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"

mkdir -p "$STATE"

vm_running() { [ -f "$STATE/qemu.pid" ] && kill -0 "$(cat "$STATE/qemu.pid")" 2>/dev/null; }

start_vm() {
  [ -f "$HOT_IMG" ] || die "没有 hot 镜像：HOT=1 bash build-image.sh --hot"
  log "启动常驻 VM"
  cp -f /usr/share/OVMF/OVMF_VARS_4M.fd "$STATE/OVMF_VARS.fd"
  rm -f "$STATE/disk.qcow2"
  qemu-img create -q -f qcow2 -F raw -b "$HOT_IMG" "$STATE/disk.qcow2"
  # D 阶段：btrfs 数据盘；每次起 VM 重建，保证验收可重复（要持久请用 DATA_KEEP=1）
  if [ "${DATA_KEEP:-0}" != "1" ]; then rm -f "$STATE/data.img"; fi
  [ -f "$STATE/data.img" ] || truncate -s 8G "$STATE/data.img"
  setsid nohup qemu-system-x86_64 \
    -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
    -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,unit=1,file="$STATE/OVMF_VARS.fd" \
    -drive file="$STATE/disk.qcow2",if=virtio,format=qcow2 \
    -drive file="$STATE/data.img",if=virtio,format=raw \
    -device virtio-vga -device virtio-rng-pci \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22" -device virtio-net-pci,netdev=n0 \
    -chardev "file,id=ser0,path=$STATE/serial.log" -serial chardev:ser0 \
    -display none -no-reboot \
    >"$STATE/qemu.out" 2>&1 &
  echo $! >"$STATE/qemu.pid"
  for _ in $(seq 1 120); do
    $SSH true 2>/dev/null && { log "VM 就绪（ssh $SSH_PORT）"; return 0; }
    sleep 1
  done
  die "VM 未在 120s 内就绪，见 $STATE/serial.log"
}

stop_vm() {
  [ -f "$STATE/qemu.pid" ] && kill "$(cat "$STATE/qemu.pid")" 2>/dev/null
  rm -f "$STATE/qemu.pid"
  log "VM 已停止"
}

inject() {
  # 只同步改动面：二进制 + 服务脚本；镜像级改动才需要重建镜像
  local bin="$WORK/artifacts/rust-target/release/ai-fused"
  if [ -x "$bin" ]; then
    $SCP -q "$bin" root@127.0.0.1:/usr/local/bin/ai-fused.new && \
    $SSH 'mv -f /usr/local/bin/ai-fused.new /usr/local/bin/ai-fused && chmod 755 /usr/local/bin/ai-fused'
  fi
  $SCP -q -r "$REPO/services/browser-pool" root@127.0.0.1:/usr/local/lib/ai-host/
  $SCP -q -r "$REPO/services/workspaced" root@127.0.0.1:/usr/local/lib/ai-host/
  $SCP -q -r "$REPO/services/dsh-plugins/dsh-daemon" root@127.0.0.1:/usr/local/lib/ai-host/dsh-daemon
  $SCP -q -r "$REPO/services/dsh-plugins/plugin-fuse-os" root@127.0.0.1:/usr/local/lib/ai-host/
  $SCP -q "$REPO/os-image/systemd/units/ai-fused.service" root@127.0.0.1:/etc/systemd/system/ai-fused.service
  $SCP -q "$REPO/os-image/systemd/units/ai-workspaced.service" root@127.0.0.1:/etc/systemd/system/ai-workspaced.service
  $SCP -q "$REPO/os-image/systemd/units/ai-workspaced.socket" root@127.0.0.1:/etc/systemd/system/ai-workspaced.socket
  $SCP -q "$REPO/os-image/systemd/units/ai-data.service" root@127.0.0.1:/etc/systemd/system/ai-data.service
  $SCP -q "$REPO/os-image/systemd/units/ai-browserd.service" root@127.0.0.1:/etc/systemd/system/ai-browserd.service
  $SCP -q "$REPO/os-image/systemd/units/ai-shell-kiosk.service" root@127.0.0.1:/etc/systemd/system/ai-shell-kiosk.service
  $SCP -q "$REPO/os-image/bin/ai-shell-kiosk.sh" root@127.0.0.1:/usr/local/lib/ai-host/ai-shell-kiosk.sh
  $SCP -q "$REPO/os-image/bin/ai-shell-kiosk.sh" root@127.0.0.1:/usr/local/lib/ai-host/ai-shell-kiosk.sh
  $SCP -q "$REPO/os-image/bin/ai-data-init.sh" root@127.0.0.1:/usr/local/bin/ai-data-init.sh
  # guest 侧探针脚本也进注入清单：改断言不必重打镜像（30s 闭环）
  $SCP -q "$REPO/tools/qemu-ci/guest/collect.sh" root@127.0.0.1:/usr/local/lib/ai-ci/collect.sh
  $SSH 'mkdir -p /usr/share/ai-host/ui' 2>/dev/null || true
  $SCP -q -r "$REPO/os-image/ui/." root@127.0.0.1:/usr/share/ai-host/ui/
  $SCP -q "$REPO/os-image/systemd/units/ai-workspaced-reconcile.service" root@127.0.0.1:/etc/systemd/system/ai-workspaced-reconcile.service
  $SCP -q "$REPO/os-image/systemd/units/ai-workspaced-reconcile.timer" root@127.0.0.1:/etc/systemd/system/ai-workspaced-reconcile.timer
}

restart_services() {
  # FUSE 守护换个二进制必须先卸载旧挂载，否则 mount2 失败、/ai 变 stale
  # 非 root Chromium 用户（安全红线）：幂等创建，浏览器/审计目录交给它
  $SSH 'id ai-shell >/dev/null 2>&1 || useradd -r -M -d /var/lib/ai-shell -s /usr/sbin/nologin ai-shell; \
        mkdir -p /var/lib/ai-shell /var/lib/ai-host/audit; \
        for g in video render input; do getent group "$g" >/dev/null 2>&1 && usermod -aG "$g" ai-shell || true; done; \
        chown -R ai-shell:ai-shell /var/lib/ai-host/browser /var/lib/ai-host/audit /var/lib/ai-shell 2>/dev/null || true'
  $SSH 'systemctl stop ai-fused 2>/dev/null; systemctl stop ai-workspaced.service ai-workspaced.socket 2>/dev/null; umount -l /work 2>/dev/null; umount -l /ai 2>/dev/null; systemctl daemon-reload; systemctl enable --now ai-workspaced.socket 2>/dev/null; systemctl start ai-fused 2>/dev/null; systemctl restart ai-browserd dsh-daemon 2>/dev/null; sleep 1; systemctl is-active ai-fused'
}

smoke() {
  $SSH bash -s <<'EOF'
set -u
fail=0
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }
check "ai-fused active"        'systemctl is-active --quiet ai-fused'
for _ in $(seq 1 20); do [ -s /ai/system/info ] && break; sleep 0.5; done
check "/ai/system/info 可读"    '[ -s /ai/system/info ]'
check "/ai/browser/pool 可读"   '[ -r /ai/browser/pool ]'
check "写只读路径被拒"           '! (echo x > /ai/system/info) 2>/dev/null'
check "ai-browserd active"      'systemctl is-active --quiet ai-browserd'
# dsh-daemon 无凭证时按设计 SKIP 退出；只要求单元不是 failed
check "dsh-daemon 未 failed"    '[ "$(systemctl show -p Result --value dsh-daemon)" != "failed" ]'
# 开一个空间并驱逐（走真实 /ai 写入）
echo '{"mode":"headless","url":"https://example.com"}' > /ai/browser/new_space 2>/dev/null
sid=$(node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).space_id||"")}catch{console.log("")}})' < /ai/browser/new_space)
check "new_space 返回 space_id" '[ -n "$sid" ]'
if [ -n "${sid:-}" ]; then
  echo '{"op":"evict"}' > "/ai/browser/spaces/$sid/ctl" 2>/dev/null
  sleep 1
  st=$(node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).state||"")}catch{console.log("")}})' < "/ai/browser/spaces/$sid/meta")
  check "驱逐后 state=evicted" '[ "$st" = "evicted" ]'
fi

# /work 闸门四条拒写断言（FILE-MANAGEMENT §9）
check "顶层非 task 目录被拒"      '! mkdir /work/NOTATASK 2>/dev/null'
check "深度>3 层被拒"             '! mkdir -p /work/t900/a/b/c/d 2>/dev/null'
check "备份名被拒(.bak)"          '! touch /work/t900/x.bak 2>/dev/null'
check "备份名提示进审计"           'grep -q "use /ai/fs/snapshot" /var/lib/ai-host/audit/events.jsonl 2>/dev/null'
check "配额 200MB 生效(ENOSPC)"   '! dd if=/dev/zero of=/work/t900/big bs=1M count=201 oflag=direct 2>/dev/null'
check "/ai/fs/quota 可读"          'grep -q task_id /ai/fs/quota'
check "根分区 noatime"             'mount | grep -Eq "on / .*noatime"'

# B2：/ai/files 三件套 + 索引新鲜度（写 /work → 200ms 内入库 → 查询命中）
check "ai-workspaced.socket active" 'systemctl is-active --quiet ai-workspaced.socket'
check "/ai/files/stats 可读"        'grep -q "\"files\"" /ai/files/stats'
check "/ai/files/index 可读"        'test -r /ai/files/index'
check "空 path_prefix 被拒"         '! (echo "{}" > /ai/files/query) 2>/dev/null'
# 配额测试用掉 200MB，先腾出空间再放索引探针
rm -f /work/t900/big /work/t900/idx_probe*.md 2>/dev/null
probe="idx_probe_$(date +%s).md"
echo abcdefghij > "/work/t900/$probe"      # 11 字节（含换行）
ok=0
for i in $(seq 1 40); do
  echo "{\"path_prefix\":\"/work/t900/\",\"name_glob\":\"$probe\"}" > /ai/files/query 2>/dev/null
  if grep -q "\"path\":\"/work/t900/$probe\"" /ai/files/query 2>/dev/null && \
     grep -q '"size":11' /ai/files/query 2>/dev/null; then ok=1; break; fi
  sleep 0.1
done
check "写 /work 后 4s 内可查到（$ok）" '[ "$ok" = 1 ]'
echo "FILES_STATS $(cat /ai/files/stats | tr -d '\n' | cut -c1-220)"
echo "FILES_QUERY $(cat /ai/files/query | tr -d '\n' | cut -c1-220)"
# 反扫盘检测器：FUSE 遍历计数与 cgroup io.stat 必须可读
# C 阶段：snapshot -> restore 往返 + promote 幂等
echo '{"task_id":"t900"}' > /ai/fs/snapshot 2>/dev/null
csid=$(node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).snapshot_id||"")}catch{console.log("")}})' < /ai/fs/snapshot 2>/dev/null)
check "snapshot 返回 snapshot_id"   '[ -n "${csid:-}" ]'
check "snapshot backend=btrfs"    'grep -q "\"backend\":\"btrfs\"" /ai/fs/snapshot'
if [ -n "${csid:-}" ]; then
  echo "{\"task_id\":\"t900\",\"snapshot_id\":\"$csid\",\"confirm\":true}" > /ai/fs/restore 2>/dev/null
  check "restore 成功"              'grep -q "\"ok\":true" /ai/fs/restore'
fi
check "snapshots 列表可读"          'grep -q "snapshot_id" /ai/fs/snapshots'
check "snapshots 含成本字段"        'grep -q "exclusive_kb" /ai/fs/snapshots'
check "/ai/fs/quota 含快照成本"     'grep -q "snapshots_exclusive_kb" /ai/fs/quota'
# 保留策略：连打 6 个快照，保留数必须 <=5 且出现 prune 审计
for i in 1 2 3 4 5 6; do echo '{"task_id":"t900"}' > /ai/fs/snapshot 2>/dev/null; done
snapn=$(node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).total||0)}catch{console.log(-1)}})' < /ai/fs/snapshots 2>/dev/null)
check "快照保留 <=5（实际 ${snapn}）" '[ "${snapn:-99}" -le 5 ]'
check "有 snapshot.pruned 审计"      'grep -q "snapshot.pruned" /var/lib/ai-host/audit/events.jsonl'
echo cstage-probe > /work/t900/promote_probe.txt 2>/dev/null
echo '{"task_id":"t900","source_path":"promote_probe.txt"}' > /ai/artifacts/promote 2>/dev/null
check "promote 第一次成功"          'grep -q "\"ok\":true" /ai/artifacts/promote'
echo '{"task_id":"t900","source_path":"promote_probe.txt"}' > /ai/artifacts/promote 2>/dev/null
check "promote 幂等（dedupe_hit）"  'grep -q "\"dedupe_hit\":true" /ai/artifacts/promote'
# 任务六态（M1）：建任务 → pause → resume → complete → 终态拒绝
echo '{"label":"HOT_TASK","prompt":"smoke"}' > /ai/tasks/new 2>/dev/null
htid=$(node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).task_id||"")}catch{console.log("")}})' < /ai/tasks/new 2>/dev/null)
check "tasks/new 返回 task_id"       '[ -n "${htid:-}" ]'
if [ -n "${htid:-}" ]; then
  echo '{"op":"pause"}' > "/ai/tasks/$htid/ctl" 2>/dev/null
  check "pause → paused"             'grep -q "\"state\":\"paused\"" /ai/tasks/$htid/ctl 2>/dev/null || grep -q paused /ai/tasks/$htid/status'
  echo '{"op":"resume"}' > "/ai/tasks/$htid/ctl" 2>/dev/null
  echo '{"op":"complete"}' > "/ai/tasks/$htid/ctl" 2>/dev/null
  check "complete → done"            'grep -q "done" /ai/tasks/$htid/status'
  echo '{"op":"resume"}' > "/ai/tasks/$htid/ctl" 2>/dev/null
  check "终态非法迁移被拒"            'grep -q "EINVAL" /ai/tasks/$htid/ctl'
fi
check "summary 带六态计数"            'grep -q "\"states\"" /ai/tasks/summary'
check "任务迁移写入审计"              'grep -q "task\." /var/lib/ai-host/audit/events.jsonl'
check "检测器 fuse-ops 就绪"        '[ -s /var/lib/ai-host/index/fuse-ops.json ]'
check "cgroup io.stat 可读"         '[ -r /sys/fs/cgroup/ai.slice/ai-core.slice/io.stat ]'
echo "QUOTA $(cat /ai/fs/quota | tr -d '\n' | cut -c1-200)"
echo "WORK_LS $(ls -la /work 2>/dev/null | head -5 | tr '\n' '|')"
# Phase 2 里程碑链：真实站点 → snapshot → evict → 重开 + Cookie 零泄漏
chain=$(node /usr/local/lib/ai-host/browser-pool/browser-chain.mjs 2>/tmp/chain.err | tail -1)
echo "CHAIN $chain"
check "里程碑链（真实站点+snapshot+重开+cookie 零泄漏）" 'echo "$chain" | grep -q "\"ok\":true"'
if ! echo "$chain" | grep -q '"ok":true'; then echo "CHAIN_ERR $(tail -2 /tmp/chain.err | tr '\n' '|')"; fi
exit $fail
EOF
}

main() {
  local t0 t1
  t0=$(date +%s)
  vm_running || start_vm
  inject
  restart_services >/dev/null
  local smoke_out
  smoke_out="$(smoke)"
  echo "$smoke_out"
  t1=$(date +%s)
  local secs=$((t1 - t0))
  if echo "$smoke_out" | grep -q '^FAIL'; then
    log "热注入完成（${secs}s），但有断言失败"
    exit 1
  fi
  log "热注入 + 冒烟完成：${secs}s（目标 ≤90s）"
  echo "$secs" >"$STATE/last-round-secs"
}

case "${1:-}" in
  --stop) stop_vm ;;
  --restart-vm) stop_vm; start_vm ;;
  *) main ;;
esac
