# 内存账本（4GB 机型，QEMU/KVM 实测）

口径：**KPI 用 `free -m` 的 used 列**（RFC §1.3 原文），PSS 只作拆解。
采集点：`udevadm settle` 之后 2s（稳态，不含开机瞬间的 7–8 个 udev-worker）。

## 当前快照（run `20261125T004742`）

```text
               total        used        free      shared  buff/cache   available
Mem:            3910         273        3732           4          52        3637
Swap:           3909           0        3909
```

| 项 | MB | 说明 |
| --- | --- | --- |
| MemTotal | 3910 | QEMU 4GB |
| MemFree | 3732 | 真正空闲 |
| Cached | 52 | 页缓存（大部分可回收） |
| Buffers | 7 | |
| Slab | 29 | 其中 SReclaimable 8 / SUnreclaim 21 |
| PageTables | 1 | |
| KernelStack | 1 | |
| Shmem | 4 | tmpfs |
| **用户态 PSS 合计** | **19** | 全部进程加起来才 19MB |
| **free used** | **273** | = 3910 − available(3637) |

## 273MB 到底是谁吃的

把 meminfo 加起来：`free 3732 + cached 52 + slab(reclaimable) 8 + buffers 7 ≈ 3799`，
距离 3910 还差 **约 111MB** —— 这部分是内核自身（内核 text/data、vmalloc、zram 元数据、
驱动、reserved），不体现在任何进程的 RSS/PSS 里。

所以：

- **用户态只占 19MB**（systemd 12MB、networkd 9MB、journald 8MB、logind 8MB、
  ai-fused 2MB、udev-worker 峰值合计 ~40MB 但会退出）
- **内核侧 ~111MB**（不可回收）
- **页缓存 52MB**（可回收，但 `available` 已经算过一部分）

结论：**继续抠用户态收益极小**（总共才 19MB）。要再往 250MB 降，只能动内核或换底座。

## 可选动作（按收益排序，需拍板）

| 动作 | 预估收益 | 代价 |
| --- | --- | --- |
| 裁内核模块（`/etc/modprobe.d` 黑名单 + 不装 modules-extra） | 10–30MB | 老机外设兼容性风险，Phase 4 才敢动 |
| 换更小的底座（Alpine/busybox-init 或 bootc 的 Fedora CoreOS 变体） | 50–100MB | 与 RFC §10.2 D1 决策绑定 |
| 关 systemd-networkd + resolved（CI 镜像专用） | ~12MB | CI 里没有 DHCP/DNS，dsh 联网测试要另配 |
| 关 logind（CI 镜像专用） | ~8MB | 合盖策略无法测 |
| 关 journald（改用内存环形缓冲） | ~8MB | 失去 journald 错误采集 |

**不建议**做 `drop_caches`、把探针挪到采样之后再跑之类"让数字好看"的操作。

## dsh 上线后的内存预估（关键风险）

实测：`dsh --profile headless` 启动即报 `MISSING_CREDENTIAL` 退出前，**峰值 RSS 328MB**
（Node 24 + 671 个包，headless profile 全量加载）。

| 场景 | used 预估 |
| --- | --- |
| 当前（dsh 只在需要时拉起，常驻 0） | 273MB |
| dsh-daemon 常驻、刚启动完 | 500–600MB（273 + 328 − 共享部分） |
| dsh 常驻稳态（GC 之后） | 400–500MB |

**按 280MB 红线，dsh 无法常驻。** 三条路：

1. 4GB 机型把红线改成 500MB（dsh 常驻），8GB 机型维持 280MB；
2. dsh 按需拉起（每次任务 fork 一个，任务结束退出）—— 代价是每次冷启动 2–4s；
3. Phase 2 做 dsh 瘦身（只装 headless 需要的插件，剔掉 tui/web/anthropic/google 等），
   目标把峰值压到 150MB 以内。

这条需要 Chief 拍板，已写进 `docs/BLOCKERS.md` B2。
