# 自闭环认证记录（改代码 → ci.sh → 读日志 → 修复）

闭环不是"跑通一次"，而是**我能从失败日志里自己定位并修好**。下面是本轮真实发生的一串问题，
每条都记录了：现象 → 从哪条日志看出来 → 根因 → 修法 → 复跑结果。

工具：`bash tools/qemu-ci/ci.sh`（契约 → 构建 → 4GB QEMU 启动 → 采集 → 解析 → schema 校验 → 写拒绝断言）

---

## 案例 1：ai-fused 服务 active，但 /ai 没挂上

**现象**：`summary.md` 里 `ai-fused 服务: active`，但 `挂载点 /ai: 缺失`，schema 校验 FAIL。

**日志定位**（`out/<id>/serial.log`）：
```text
ai_fused_active=active
MOUNT_MISSING
--- journalctl -u ai-fused ---
ai-fused: mounting /ai/* at /ai          <- 程序说它挂了，可是外面看不见
```

**根因**：`ai-fused.service` 里写了 `PrivateTmp=yes`。systemd 会因此创建私有 mount namespace，
FUSE 挂载只存在于该命名空间内，其他进程（合成器、dsh）看不到。

**修法**：删掉 `PrivateTmp` / `ProtectSystem=strict` 这类会开私有挂载命名空间的选项，并在单元里写明原因。

**复跑**：`挂载点 /ai: 存在`，`/ai/system/info: 解析成功（hostname=ai-host-ci …）`，schema PASS。

---

## 案例 2：二进制能跑却启动即崩（服务反复 activating）

**现象**：镜像构建成功，guest 里 `ai-fused` 反复重启，`/ai` 始终没有。

**定位**：`ldd` 本机二进制：
```text
libfuse3.so.3 => /lib/x86_64-linux-gnu/libfuse3.so.3
```
guest 的 minbase rootfs 里没有 `libfuse3-3`，动态链接器直接失败。

**根因**：`fuser` 默认特性会链接 libfuse3。

**修法**：`fuser = { version = "0.15", default-features = false, features = ["abi-7-31"] }`
→ 纯 Rust 走 `/dev/fuse`，镜像里不需要任何 libfuse 动态库（`ldd` 里 fuse3 计数 = 0）。

---

## 案例 3：PSS 在 guest 里恒为 0

**现象**：`svc=ai-fused rss_mb=2 pss_mb=0`，但 `grep '^Pss:' /proc/<pid>/smaps_rollup` 明明有值
（`Pss: 1026 kB`）。

**排查过程**（每轮都是 ci.sh 跑一次、读 serial 再改）：
1. 先怀疑 awk 实现差异 → 在 ai-host-build 里装 mawk 复现，`mawk` 解析正常，排除；
2. 直接传 `/proc/<pid>/smaps_rollup` 给 awk → 仍 0；改成 `cat file | awk` → 仍 0；
3. 改成 `grep -m1 '^Pss:' | tr -cd '0-9'` → 仍 0，而同一 shell 里紧跟着的 `grep -c` 能读到 1 行；
4. 加 `smaps`（非 rollup）回退 → 仍取不到。

**结论**：这个 6.8 guest 内核上，`smaps_rollup` 的 `Pss:` 行对该进程报 0，属内核/伪文件行为，
不是脚本写错。**不伪装成 0**：取不到时输出 `n/a`，同时用 RSS + cgroup `MemoryCurrent` 做交叉验证
（ai-fused：RSS 2MB / cgroup 1MB，两者自洽）。红线判定用**全系统 PSS 和**（同一次采样 16–20MB）。

**影响**：单进程 PSS 这一列对 ai-fused 暂不可用，已在 `docs/RUN-REPORT.md` 标为已知限制。

---

## 案例 4：空载内存被自己的探针污染

**现象**：加了 node 插件自检后，`无头空载内存` 从 269MB 跳到 285MB（红线 280MB FAIL）。

**根因**：`free -m` 采样点排在 node 探针之后，测到的是"探针运行时"而不是空载。

**修法**：把基线采样挪到报告最前面（任何探针启动之前），另加一处"探针跑完"的采样做对照：
```text
Mem: 3910  277 used    <- baseline（空载）
Mem: 3910  274 used    <- after agent probe
```
同时对 journald 加 32MB/16MB 上限（RFC §3.1），减少常驻。

---

## 现在的闭环状态

| 检查项 | 结果 |
| --- | --- |
| 契约正例 | 24/24 PASS |
| 契约反例 | 8/8 被正确拒绝 |
| QEMU 开机（kernel+userspace） | 2.08s |
| 空载 free -m used | 274–284MB（贴着 280 红线，见下） |
| 全系统 PSS 和 | 16–20MB |
| guest 内 `/ai/system/info` schema | PASS |
| guest 内 `/ai/tasks/summary` schema | PASS |
| 只读路径写入拒绝（EROFS） | PASS |
| 三次连续跑（不清理） | 全部 exit 0 |

**尚未达标**：`free -m used` 在 274–284MB 之间波动，贴着 280MB 红线。下一轮先做减法
（journald 已限、e2scrub/apt timer 待关、udev 收敛），再决定是否需要把 node 从 CI 镜像挪出去。
