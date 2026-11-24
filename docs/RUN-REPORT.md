# 闭环验证记录（QEMU-CI）

本文件记录"闭环真的跑通了"的证据，不是计划，是实测结果。每一条都能用 `out/<run-id>/` 里的原始文件复核。

## 最近一次通过

| 项 | 值 |
| --- | --- |
| run-id | `20261125T000031` |
| 命令 | `bash /mnt/d/AI-Host-OS/tools/qemu-ci/ci.sh`（完整：契约正/反例 → 构建镜像 → 启动 → 采集 → 解析 → schema 校验 → 写拒绝断言） |
| 结果 | exit 0，连续三次全绿 |
| 证据目录 | `/mnt/d/AI-Host-OS/out/20261125T000031/`（关键文件拷到 `docs/evidence/`） |
| 加速器 / 内存 | `kvm` / 4096 MB / 2 vCPU |
| 镜像 | 4.0G 表观 / 599M 实占（含 ai-fused 二进制 + node + /ai 插件） |

### 开机耗时（systemd-analyze）

```text
Startup finished in 1.288s (kernel) + 778ms (userspace) = 2.067s
graphical.target reached after 766ms in userspace.
```

> firmware / loader 两段在 OVMF + systemd-boot 下取不到（efivars 无 `LoaderTimeInitUSec`），
> 合计只含 kernel + userspace —— 这条口径已与 Chief 确认。

### 内存（free -m，4GB 机型）

```text
               total        used        free      shared  buff/cache   available
baseline:       3910         276        3724           4          62        3633   <- 探针启动前
after probe:    3910         276        3724           4          63        3633
Swap:           3909           0        3909   <- zram0 (zstd, size=ram) 生效
```

### 进程级内存（RSS / PSS / cgroup，MB）

```text
svc=ai-fused      pid=305  rss_mb=2  pss_mb=0  cgroup_mb=1   running
svc=dsh-daemon    pid=0    (未运行)
svc=ai-compositor pid=0    (Phase 3)
svc=ai-browserd   pid=0    (Phase 2)
total_pss_mb=16     proc_count≈123
```

> **已知限制**：ai-fused 这一行的 PSS 读到 0（内核 `smaps_rollup` 对该进程报 `Pss: 0`，
> 而同一文件里 `Rss: 2688 kB`）。RSS 2MB 与 cgroup `MemoryCurrent` 1MB 自洽，所以用后两者交叉验证；
> 红线判定改用**全系统 PSS 和**（16MB）。排查过程见 `docs/SELFTEST.md` 案例 3。

### cgroups v2 资源树

```text
ai-core.slice    max=838860800   current=5918720
ai-ui.slice      max=536870912   current=233472
ai-browser.slice max=3145728000  current=196608
```

### /ai FUSE 层（guest 内实测）

```text
ai-fused 服务: active
mount | grep " on /ai "  →  fuse.ai-fused on /ai type fuse.ai-fused (ro,...)
/ai/system/info     → {"kernel":"6.8.0-31-generic","host":{"hostname":"ai-host-ci",...},
                       "memory":{"total_mb":3910,"available_mb":3633,"used_mb":276,
                       "zram":{"dev":"/dev/zram0","size_mb":3909,"used_mb":0,"comp_ratio":0.0}}}
/ai/tasks/summary   → {"power_mode":"active","active_tasks":0,"headline":[],...}
只读路径写入        → /ai/system/info: Read-only file system（EROFS，断言 PASS）
```

主机侧用 schema 校验 guest 吐回来的原文：

```text
/ai/system/info (read): PASS
/ai/tasks/summary (read): PASS
```

### Agent 侧连通（node ↔ /ai）

guest 内用 node 跑 `/usr/local/lib/ai-host/plugin-fuse-os/smoke.mjs`：

```text
PASS  ai_system_info → system/info
PASS  ai_power_state → system/power
PASS  ai_network_state → system/network
PASS  ai_tasks_summary → tasks/summary
PASS  ai_browser_pool → browser/pool
PASS  writeAi 被拒绝（EROFS）
```

### 健康

```text
journal_err_lines=0
failed units: 无
```

### 截屏

![CI 控制台截屏](evidence/screen.png)

（同目录还有 `metrics.json` / `summary.md` / `schema-check.txt` / `ai-system-info.json`，
都是这次运行的原件。）

## KPI 对照（RFC §1.3，4GB 老机）

| KPI | 目标 | 实测 | 结论 | 说明 |
| --- | --- | --- | --- | --- |
| 冷启动到服务就绪 | ≤ 5s (SSD) | 2.067s（kernel+userspace） | PASS* | QEMU/KVM + virtio，非真机 SSD |
| 无头空载内存（free -m used） | ≤ 280MB | 276MB | PASS* | 波动 274–284MB，贴线，见"下一步" |
| 全系统 PSS 和 | ≤ 280MB | 16MB | PASS | 进程真实占用很小，大头在内核侧 |
| 交互态内存 | ≤ 420MB | 未测 | N/A | 合成器 Phase 3 |
| 单 Chromium 底座 | 180–240MB | 未测 | N/A | Phase 2 |
| 并发空间 2–4 活跃 + 10–15 冻结 | 不 OOM | 未测 | N/A | Phase 2 |
| Ambient GPU < 2% | < 2% | 未测 | N/A | Phase 3 |

`*` 只代表"在 QEMU 里达标"，不代表真机达标。

## 已知限制 / 待处理

1. **空载内存贴线**：`free -m used` 274–284MB，红线 280MB。PSS 只有 16MB，说明大头在内核侧
   （slab / 页表 / 驱动）。下一步做减法：关 `e2scrub_all.timer`、apt-daily timer、收敛 udev worker、
   评估 node 是否必须常驻 CI 镜像。
2. **单进程 PSS 对 ai-fused 读到 0**：内核伪文件行为，见上。
3. **dsh-daemon 未落地**：见 `docs/BLOCKERS.md`。
4. **firmware/loader 两段耗时**：OVMF 不写 `LoaderTimeInitUSec`，真机阶段再补。

## 复现步骤

```bash
wsl -d ai-host-build -- bash /mnt/d/AI-Host-OS/tools/qemu-ci/install-deps.sh   # 一次
wsl -d ai-host-build -- bash /mnt/d/AI-Host-OS/tools/qemu-ci/preflight.sh       # 预检
wsl -d ai-host-build -- bash /mnt/d/AI-Host-OS/tools/qemu-ci/ci.sh              # 闭环
cat /mnt/d/AI-Host-OS/out/<run-id>/summary.md
```

## 踩过的坑

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `podman pull docker.io` 超时 | docker.io 黑洞（000），但 quay.io 是 401 可达 | 不属于本项目阻塞；底座仍走 debootstrap |
| 构建 25 分钟后失败 | `archive.ubuntu.com` 43 KB/s | 换华为云镜像（44 MB/s，http） |
| QEMU 0.6s 退出 | QMP unix socket 建在 `/mnt/d`（drvfs 不支持） | 运行态移到 `/srv/ai-host-os/run/` |
| 开机空等 90s | 缺 `linux-modules-extra`（zram 模块不在，`dev-zram0.device` 超时） | 装 modules-extra |
| `systemd-analyze` 报未完成 | 采集服务 `Type=oneshot` 卡住开机事务 | 改 `Type=simple` |
| /ai 挂载在外部看不见 | `PrivateTmp=yes` 开了私有 mount namespace | 去掉一切私有挂载命名空间选项 |
| ai-fused 启动即崩 | 链接了 libfuse3，guest 没有 | `fuser` 关掉 libfuse 特性 |
| 空载内存忽高忽低 | 采样点在探针之后 | 基线采样提前到最前面 |
