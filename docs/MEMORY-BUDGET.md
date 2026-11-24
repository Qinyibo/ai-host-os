# 内存账本与运行模式分层（4GB / 8GB）

口径：**KPI 用 `free -m` 的 used 列**（RFC §1.3 原文），PSS 只作拆解。
采样点：`udevadm settle` + 等 udev-worker 全部退出后再采（稳态）。

## 一、4GB 机型（默认模式）：dsh 按需拉起

| 组件 | 常驻内存 | 说明 |
| --- | --- | --- |
| 底座（内核 + systemd + 网络 + journald + ai-fused） | **257–287MB**（5 次冷启读数：257/261/271/273/287，p50=271，p95=284） | 见下方拆解 |
| `dsh-daemon` supervisor（bash） | **3MB** | 实测，任务前后都是 3MB |
| 每个任务的 dsh 进程 | **309–338MB 峰值**，任务结束即释放 | 冷启 **3.5s**（mock provider，本机 QEMU） |

三次连续任务实测（run `20261125T021317` 系列）：

```text
supervisor_rss_mb=3          supervisor_rss_after_mb=3     <- 不涨
task-01 rc=0 duration=3.5s peak_rss=338MB
task-02 rc=0 duration=3.5s peak_rss=310MB
task-03 rc=0 duration=3.5s peak_rss=325MB
results_with_total=3/3                                     <- 三次都读到 /ai
```

结论：**4GB 模式下常驻开销 = 底座 + 3MB**，dsh 的内存只在任务期间占用。

## 二、8GB 机型：dsh 可以常驻（单独记账）

| 项 | 预算 |
| --- | --- |
| 底座 | 268–287MB |
| dsh-daemon 常驻（Node + headless profile） | 400–600MB（峰值 328–338MB + 运行期增长） |
| 合计 | **~700–900MB** |

这一档**不参与 280MB 那条线**，单独看。要开启常驻，把 `DSH_KEEP_WARM=1` 交给 `dsh-daemon`（Phase 2 实现）。

## 三、当前 268–287MB 的构成（run `20261125T021317`）

```text
               total        used        free      shared  buff/cache   available
Mem:            3910         287        3713           4          63        3622
```

| 项 | MB |
| --- | --- |
| 用户态 PSS 合计（所有进程） | **19–20** |
| Cached（可回收页缓存） | 62–64 |
| Slab（SReclaimable 8 / SUnreclaim 21） | 29–31 |
| PageTables / KernelStack / Shmem | 1 / 1 / 4 |
| 内核自身（text/data/vmalloc/reserved，推算） | **~110–120** |
| `free used` = total − available | 268–287（**波动 ±10MB**） |

**关键事实**：用户态只有 19MB，继续抠服务收益极小（关掉 networkd+resolved+logind 也只省十几 MB，
实测只掉了 1MB）。要进 260 必须动内核（裁 modules-extra、换更瘦的 kernel config）或换底座。

## 四、已做的裁剪（都有实测）

| 动作 | 实测效果 |
| --- | --- |
| journald 限 32MB/16MB | 保住，无回归 |
| 关 e2scrub / apt-daily / fstrim / motd / tmpfiles-clean / timesyncd | ~1MB（可忽略） |
| dsh-daemon 无凭证时不启动 dsh（避免 1.3GB 包进 page cache） | **-45MB**（276→273 的关键） |
| mock provider 不随机启动 | 避免 +40MB |

## 五、下一步（要进 ≤260 的动作，Phase 2）

1. 裁 `linux-modules-extra`（114MB，含大量老机用不到的模块）→ 预估 -10~30MB，但要先锁白名单硬件。
2. 自编译 kernel（关掉无关子系统）→ 预估 -30~50MB，代价是维护成本。
3. 换底座（Alpine / 精简 Fedora）→ -50~100MB，与 D1 决策绑定。
4. 接受 4GB 机型稳态 270–290MB，把红线按"可用内存"口径重算（需你拍板）。
