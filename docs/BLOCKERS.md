# 阻塞项与待拍板

## B1. dsh-daemon：mock provider 闭环已跑通（不引入真 key）

**做法**（按决定：不把真 key 放进 CI）：

- 官方包 `@deepseek-ai/dsh@0.2.2-rc.5` + Node 24.22.3 已进镜像。
- 本地 `mock-provider`（Node，`services/dsh-plugins/mock-provider/`）实现 **Anthropic Messages 协议**，
  监听 `127.0.0.1:8788`；先回 `tool_use`（按工具 schema 的 `required` 造参数），拿到 `tool_result` 后回最终文本。
  请求逐条落 `/var/lib/ai-host/mock-provider/requests.jsonl`。
- dsh 用 `DEEPSEEK_BASE_URL=http://127.0.0.1:8788` + `DEEPSEEK_API_KEY=mock-...` 指过去。

**实测**（结构化字段已进 `metrics.json`，CI 直接读 JSON 断言）：

```text
mock_provider: active=active requests=12 last_tool=read
dsh_tasks:     done 3/3  rc_all_zero=true  avg=3.8s  peak=352MB
dsh_supervisor: rss=3MB  rss_after=3MB（不涨）
```

**待定**：真实模型 key 是否需要（当前 Phase 1 不需要；Phase 2 若要做真实任务，用 `request_secret` 走安全通道，不进镜像/仓库）。

## B2. 280MB 红线：按运行模式分层（4GB 档已实现）

- **4GB 默认**：supervisor 常驻 3MB，dsh 每任务 fork（冷启 3.5s / 309–338MB 峰值），任务结束释放。
- **8GB**：可常驻，预算 400–600MB，单独记账（Phase 2 加 `DSH_KEEP_WARM`）。
- 底座稳态 `free -m used` 实测 **257–287MB**（5 次冷启分布），用户态 PSS 仅 ~20MB。

## B3. A/B 回滚：GRUB + grubenv 已跑通（PASS）

**实现**：引导改 GRUB（`grub-mkimage` 生成 `BOOTX64.EFI` + `/boot/grub/grub.cfg`），
`grubenv` 用 `grub-editenv` 创建（1024 字节合法环境块），计数用**字符串比较**驱动（不依赖 GRUB 算术）：

```text
boot_counter=2 → 第 1 次试 B；=1 → 第 2 次试 B；否则落 A
进 userspace 后 ai-boot-health.service 执行：
    grub-editenv /boot/efi/boot/grub/grubenv set boot_success=1 boot_counter=-1
```

**演练实测**（`out/rollback-20261125T034841/rollback.json`，已拷到 `docs/evidence/rollback-drill.json`）：

```json
{"drill_boots":3,"slots":["B","B","A"],"userspace_reached":["no","no","yes"],
 "fell_back":true,"final_entry":"A","boot_success":"1","boot_counter":"-1",
 "success_path":{"slot":"B","userspace_reached":"yes","boot_success":"1"}}
```

- 第 1、2 次落 B（`root=/dev/vda9` 不存在 → initramfs `ALERT!`），第 3 次自动落 A 并进 userspace；
- 回滚后 `boot_success=1 / boot_counter=-1`；
- 成功路径（B 正常）停在 B、标记成功，**不误回滚**。

**踩过的两个坑**：
1. `grubenv` 手写文本不是合法环境块 → `load_env` 失败 → 永远默认 A；改用 `grub-editenv create/set`。
2. guest 里缺 `grub-editenv`（provisioned rootfs v3 缓存里没有 grub-common）→ 健康单元静默跳过；
   提升 `PROVISION_VER=5` 重打缓存后正常。

**历史记录**：最初试 systemd-boot `+3-0-` 条目名做 boot counting，实测计数不递减（4 次启动条目名不变），已放弃。

**剩余**：真机 ESP 写入权限与掉电一致性未验证（Phase 4）。

## B5. AGPL / GPL 依赖的对外分发合规

**背景**：Phase 2/3 候选里混有 copyleft 组件（清单见 [`ARCH-CANDIDATES.md`](ARCH-CANDIDATES.md)）：

| 组件 | 许可 | 用途 | 触发条件 |
| --- | --- | --- | --- |
| Lightpanda | AGPL-3.0 | 省内存 headless 引擎（待 spike） | 对外提供网络服务 → 需开源相应修改 |
| RustDesk | AGPL-3.0 | 远程桌面画面层 | 同上 |
| Sunshine | GPL-3.0 | 低延迟串流（备选） | 分发二进制需提供源码 |
| niri | GPL-3.0 | **仅阅读源码**，不引入 | 抄代码即传染 |

**约束**：

1. 产品自身开源（Apache-2.0）时，随附 copyleft 组件不构成额外负担，保留许可证与 NOTICE 即可。
2. 若将来闭源分发：只能以**独立二进制/独立包**随附（独立进程、不静态链接、不改源码），NOTICE 写明来源与许可证链接。
3. AGPL 的"网络服务"条款只在把组件包装成对外服务时触发；当前设计是本地随附，不触发。
4. 新引入 copyleft 依赖必须先登记再进代码；niri 只读不抄，review 按"来源可疑代码"检查。

## B8. 架构偏离 RFC：冻结不承担内存回收，内存态改三态

**RFC 原文（§5.2）**：`Frozen-Throttled`（挂起冻结）"调用 CDP `Page.setLifecycleState(frozen)` + cgroup.freeze=1，
内存页由 zram 自动压缩，约 15–25MB"。

**实测与原因**（spike `docs/spikes/browser-memory.md`）：

| 手段 | 实测 | 判断 |
| --- | --- | --- |
| CDP `Page.setWebLifecycleState(frozen)` | 20/20 成功，内存 **-99 ~ +5MB（无收益）** | 不能用来回收内存 |
| `cgroup.freeze=1` | **不采用、不测** | Chromium 渲染进程按 site-instance 分配，同站点多 context 共用 renderer；cgroup 只能冻整树，"每空间独立冻结"= 每空间一个 Chromium 实例（+50–80MB/实例），与单共享底座冲突 |
| 驱逐（disposeBrowserContext） | **释放 396–705MB** | ✅ 采用，重建 3.0s |

**因此**：

1. 内存回收机制 = **驱逐**；`Frozen` 若保留，只表示 **CPU/timer 节流**（降发热/功耗），不承诺省内存。
2. 内存四态 → **三态**：`Active-Visible` / `Warm-Headless` / `Evicted`。
3. "4GB 2–4 活跃 + 10–15 冻结" 改写为 **"2–4 活跃 + 10–15 个可驱逐空间"**。
4. 实测每空间 PSS **15.6–16.7MB**（excalidraw / diagrams.net），合成 DOM 压力页 15.4MB；
   RFC 的 35–60MB 假设**未被打破**（实测更低），但还缺"资源重型"上限样本，不作"RFC 偏高"的结论。

**未来备选**：极端隔离场景（需要单空间独立冻结）才考虑"每空间独立 Chromium 实例"，仅记录不实现。

## B6. 已知技术债

1. `ai-fused` 单进程 PSS 在该 guest 内核读 0（`smaps_rollup` 行为），用 RSS + cgroup 交叉验证。
2. firmware/loader 启动耗时在 OVMF 下不可得，KPI 只统计 kernel + userspace（口径已确认）。
3. dsh 1.3GB node_modules → 镜像 2.1GB；Phase 2 做 headless 瘦身。
4. `/ai/ui/cursor_target` 契约尚未写进 `schemas/`（实现阶段再加）。

## B7. 冷启内存：门槛按 2026-11-25 决议改为 p50≤275 / p95≤290（已闭）

**口径**（Chief 拍板）：RFC §1.3 的 "≤280MB" 按**典型值（p50）**理解；p95 允许轻微越线，
原因写清：用户态 PSS 仅 ~20MB，大头是内核 ~110MB 不可回收，而 **RFC §1.2 明确不自研内核**，
所以不裁内核、不换底座。

**三项不碰内核的减法**（本轮实测）：

| 动作 | 结果 |
| --- | --- |
| journald 内存日志上限（SystemMaxUse=32M / RuntimeMaxUse=16M） | 已在上限内：磁盘占用 8.0M，RSS 8MB（无新增收益） |
| 只留 tty1 getty，mask tty2–6 | 实测本来就没有额外 getty 在跑（getty@tty2–6 未启用），收益 0 |
| 关 systemd-resolved，DNS 直接落 /etc/resolv.conf | **省 ~5MB**，且去掉一个常驻单元 |

**分布对比**（同镜像、5 次冷启）：

```text
减之前: [257, 261, 271, 273, 287]  p50=271.0  p95=284.2
减之后: [264, 266, 270, 272, 273]  p50=270.0  p95=272.8   -> p95 -11.4MB
```

按"省 ≥10MB 就把门槛收紧"的规则，当时把门槛收紧到 **p50 ≤ 270 / p95 ≤ 285**。

**2026-11-25 决议（本条收口的依据）**：

- B2 把 `ai-workspaced` 加进镜像后，冷启空载一度到 **315MB**（那一个 Node 进程 RSS 52.8MB / cgroup 58MB）。
- 改成 **systemd socket activation + 空闲 60s 退出**后：空闲常驻 **0MB**（unit `MemoryCurrent=unset`、
  无进程、socket 仍 active），活跃期峰值 52MB 只在索引/查询窗口出现。首次查询冷启 **58ms**，热查询 2–6ms。
- 重新测 5 次：`[267, 272, 275, 278, 286]` p50=275.0 p95=284.4。**45MB 回归已打到 0**，剩 5MB 不追：
  5 次跨度 267–286（19MB）比这 5MB 差距还大，**当前测量分辨率不足以判断 5MB**。
- 门槛因此改为 **p50 ≤ 275 / p95 ≤ 290**（RFC 原文典型值 ≤280，p50=275 仍满足原文；270 是自加收紧目标），
  采样从 5 次改 7 次让 p50 更稳。`ci.sh --with-distribution` 断言同步改读新门槛。
  > 注（2026-11-27）：btrfs 数据卷接入后该门槛再被 [D17](RFC-DEVIATIONS.md) 取代为 **p50 ≤ 295 / p95 ≤ 305**，83 行所述为当时状态。
- 本条**已闭**：不再为这 5MB 投工，内存侧到此为止，转 Phase 2/3 其它项。

基线曲线写进 `docs/RUN-REPORT.md`，以后每次改动用 `mem-distribution.sh` 对比，不再单次采样。

**到此为止**：内存不再投入，转 Phase 2 浏览器池（权重 25%，当前 0%）。
