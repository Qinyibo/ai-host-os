# QEMU-CI 运行报告 `20261125T000031`

- 加速器: `kvm`  内存: **4096 MB**  vCPU: 2
- 宿主侧启动到探针就绪: **7.0 s**
- 串口日志: `serial.log`  截屏: `screen.png`  原始命令: `qemu.cmd.txt`

## 开机耗时（systemd-analyze）

| 阶段 | 秒 |
| --- | --- |
| firmware (OVMF) | - |
| loader (systemd-boot) | - |
| kernel | 1.288 |
| userspace (systemd) | 0.778 |
| **合计** | **2.067** |

> firmware / loader 两段在 OVMF + systemd-boot 组合下取不到（efivars 里没有 `LoaderTimeInitUSec`），因此合计只含 kernel + userspace；宿主侧从 QEMU 启动到探针就绪的实际耗时见 `qemu-meta.json`（本次 7.0s，含 3s timer 延迟）。

## 内存

| 项 | MB |
| --- | --- |
| 总内存 | 3910 |
| 已用 | 276 |
| 可用 | 3633 |
| swap（zram） | 0 / 3909 |
| 探针跑完时已用（含 ai-fused + node） | 276 |

## 健康

- journald priority<=err 行数: **0**
- 失败单元: 无

## cgroups v2 资源树

| slice | MemoryMax | 当前 |
| --- | --- | --- |
| ai-core.slice | 838860800 | 5918720 |
| ai-ui.slice | 536870912 | 233472 |
| ai-browser.slice | 3145728000 | 196608 |

## 进程级内存（RSS/PSS/cgroup，MB）

| 服务 | PID | RSS | PSS | cgroup MemoryCurrent | 状态 |
| --- | --- | --- | --- | --- | --- |
| ai-fused | 305 | 2 | 0 | 1 | running |
| **总 PSS（全系统）** | | | **16** | | 280MB 红线: PASS |

> `dsh-daemon` 尚未落地（Linux 侧 dsh 构建待定），所以只有 ai-fused 有数；浏览器池与合成器在 Phase 2/3 才有进程。

## /ai FUSE 层

- ai-fused 服务: **active**，挂载点 /ai: 存在
- /ai/system/info: 解析成功（hostname=ai-host-ci, kernel=6.8.0-31-generic, mem=3910MB）
- /ai/tasks/summary: 解析成功
- schema 校验：见 ci.sh 输出（`ai-system-info.json` / `ai-tasks-summary.json`）

## KPI 对照（RFC §1.3，4GB 老机目标）

| KPI | 目标 | 实测 | 结论 | 备注 |
| --- | --- | --- | --- | --- |
| 冷启动到服务就绪 | <= 5s (SSD 真机) | 2.067 s | PASS | QEMU/KVM 实测，非真机 SSD；引导层为 systemd-boot 直启 |
| 无头空载内存 | <= 280MB (无头空载) | 276 MB | PASS | 空载基线在探针启动前采样（free -m used） |
| 全系统 PSS 和 | <= 280MB (全系统 PSS 和) | 16 MB | PASS | 同一时刻所有进程 smaps_rollup 的 Pss 之和，比 free -m used 更接近真实占用 |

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
INFO  全系统 PSS 和 = 16 MB（红线 280MB）
```
