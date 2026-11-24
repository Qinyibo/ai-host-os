# QEMU-CI 运行报告 `20261125T004742`

- 加速器: `kvm`  内存: **4096 MB**  vCPU: 2
- 宿主侧启动到探针就绪: **13.1 s**
- 串口日志: `serial.log`  截屏: `screen.png`  原始命令: `qemu.cmd.txt`

## 开机耗时（systemd-analyze）

| 阶段 | 秒 |
| --- | --- |
| firmware (OVMF) | - |
| loader (systemd-boot) | - |
| kernel | 1.351 |
| userspace (systemd) | 0.763 |
| **合计** | **2.114** |

> firmware / loader 两段在 OVMF + systemd-boot 组合下取不到（efivars 里没有 `LoaderTimeInitUSec`），因此合计只含 kernel + userspace；宿主侧从 QEMU 启动到探针就绪的实际耗时见 `qemu-meta.json`（本次 13.1s，含 3s timer 延迟）。

## 内存

| 项 | MB |
| --- | --- |
| 总内存 | 3910 |
| 已用 | 273 |
| 可用 | 3636 |
| swap（zram） | 0 / 3909 |
| 探针跑完时已用（含 ai-fused + node） | 268 |

## 健康

- journald priority<=err 行数: **0**
- 失败单元: 无

## cgroups v2 资源树

| slice | MemoryMax | 当前 |
| --- | --- | --- |
| ai-core.slice | 838860800 | 6586368 |
| ai-ui.slice | 536870912 | 237568 |
| ai-browser.slice | 3145728000 | 208896 |

## 进程级内存（RSS/PSS/cgroup，MB）

| 服务 | PID | RSS | PSS | cgroup MemoryCurrent | 状态 |
| --- | --- | --- | --- | --- | --- |
| ai-fused | 305 | 2 | 0 | 1 | running |
| **总 PSS（全系统）** | | | **19** | | 280MB 红线: PASS |

> `dsh-daemon` 尚未落地（Linux 侧 dsh 构建待定），所以只有 ai-fused 有数；浏览器池与合成器在 Phase 2/3 才有进程。

## /ai FUSE 层

- ai-fused 服务: **active**，挂载点 /ai: 存在
- /ai/system/info: 解析成功（hostname=ai-host-ci, kernel=6.8.0-31-generic, mem=3910MB）
- /ai/tasks/summary: 解析成功
- schema 校验：见 ci.sh 输出（`ai-system-info.json` / `ai-tasks-summary.json`）

## KPI 对照（RFC §1.3，4GB 老机目标）

| KPI | 目标 | 实测 | 结论 | 备注 |
| --- | --- | --- | --- | --- |
| 冷启动到服务就绪 | <= 5s (SSD) | 2.114 s | PASS | measured under QEMU/KVM; firmware+loader not available on this OVMF setup |
| 无头空载内存 | <= 280MB (headless idle, free -m used) | 273 MB | PASS | baseline sampled before any probe starts; this is the KPI per RFC 1.3 |

> 目标：**used ≤ 250MB**（红线 280MB 留 30MB 余量给 dsh 上线）。PSS 只作拆解，不进 KPI —— 口径以 RFC §1.3 的 `free -m` 为准。

## dsh（DeepSeek Harness）

- 版本：`0.2.2-rc.5`，headless profile dump 行数：396
- dsh-daemon 服务：inactive（无凭证时按设计 SKIP，不空转）
- dsh 进程峰值 RSS：328 MB（无凭证，只量内存不跑任务）
- 缺凭证报错：`dsh: MISSING_CREDENTIAL: llm-deepseek: no API key for provider route "deepseek-official"; store DEEPSEEK_API_KEY through the credentials service (the web Models page writes it), or export DEEPSEEK_API_KEY in the launching environment|`

## meminfo 拆解（MB）

- MemTotal = 3910
- MemFree = 3732
- MemAvailable = 3642
- Buffers = 5
- Cached = 52
- Slab = 29
- SReclaimable = 8
- SUnreclaim = 21
- PageTables = 1
- KernelStack = 1
- Shmem = 4
- SwapTotal = 3909

## journald 错误样例

```
-- No entries --
```

## guest 内 /ai 输出的 schema 校验

```
/ai/system/info (read): PASS
PASS  /ai/system/info  （来自 guest 内 /ai）
/ai/tasks/summary (read): PASS
PASS  /ai/tasks/summary  （来自 guest 内 /ai）
PASS  只读路径写入被拒绝（/ai/system/info → EROFS）
INFO  全系统 PSS 和 = 19 MB（红线 280MB）
```
