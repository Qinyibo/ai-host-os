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

## B6. 已知技术债

1. `ai-fused` 单进程 PSS 在该 guest 内核读 0（`smaps_rollup` 行为），用 RSS + cgroup 交叉验证。
2. firmware/loader 启动耗时在 OVMF 下不可得，KPI 只统计 kernel + userspace（口径已确认）。
3. dsh 1.3GB node_modules → 镜像 2.1GB；Phase 2 做 headless 瘦身。
4. `/ai/ui/cursor_target` 契约尚未写进 `schemas/`（实现阶段再加）。

## B7. 冷启内存分布未达 CI 门槛（p50≤260 / p95≤275）

裁剪 modules-extra 后（模块 48→35）5 次冷启实测：

```text
values = [257, 261, 271, 273, 287] MB
p50 = 271, p95 = 284.2, min = 257, max = 287     → 门槛 FAIL
```

用户态 PSS 只有 ~20MB，大头在内核侧（约 110MB 不可回收）。三条路：

| 路径 | 预估收益 | 代价 |
| --- | --- | --- |
| 自编译内核（关无关子系统） | -30~50MB | 维护成本，Phase 2 spike 备选 |
| 再收窄 modules-extra 白名单 | -0~10MB | 收益不确定（模块只在加载时占内存） |
| 换底座（Alpine/精简 Fedora） | -50~100MB | 与 D1 决策冲突，已否 |
| 重新基线门槛（p50≤280 / p95≤300） | 0 | 需你拍板，会削弱产品承诺 |

**待拍板**：走内核裁剪 spike，还是接受 270±15MB 并把门槛改成 p50≤280 / p95≤300。
