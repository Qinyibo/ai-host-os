# 阻塞项与待拍板

## B1. dsh-daemon：mock provider 闭环已跑通（无真 key）

**做法**（按 Chief 决定：不把真 key 放进 CI）：

- 官方包 `@deepseek-ai/dsh@0.2.2-rc.5` + Node 24.22.3 已进镜像。
- 本地 `mock-provider`（Node，`services/dsh-plugins/mock-provider/`）实现 **Anthropic Messages 协议**，
  监听 `127.0.0.1:8788`；收到请求时先回一个 `tool_use`（按工具 schema 的 `required` 造参数），
  拿到 `tool_result` 后回最终文本。请求逐条落 `/var/lib/ai-host/mock-provider/requests.jsonl`。
- dsh 侧用 `DEEPSEEK_BASE_URL=http://127.0.0.1:8788` + `DEEPSEEK_API_KEY=mock-not-a-real-key`
  指过去 —— 这也是 dsh 官方支持的端点覆盖方式（`DEEPSEEK_BASE_URL`）。

**实测证据**（run `20261125T021317`）：

```text
mock_provider_active=active
dsh_task_end rc=0
dsh_task_has_total=total_mb": 3910
{"type":"final",...,"text":"已读取 /ai/system/info: total_mb=3910 ..."}
mock 请求记录：{"url":"/v1/messages","model":"deepseek-flash","stream":true,
  "decision":"tool_use","tool":"read","input":{...}}
```

**3 任务 supervisor 演练**：

```text
supervisor_rss_mb=3     tasks_done=3/3     results_with_total=3/3
task-01 rc=0 3.5s peak 338MB / task-02 rc=0 3.5s peak 310MB / task-03 rc=0 3.5s peak 325MB
```

## B2. 280MB 红线：按运行模式分层（已实现 4GB 档）

- **4GB 默认**：supervisor 常驻 3MB，dsh 每任务 fork（3.5s / 309–338MB 峰值），任务结束释放。
- **8GB**：可常驻，预算 400–600MB，单独记账（Phase 2 加 `DSH_KEEP_WARM`）。
- 底座稳态 `free -m used` = **268–287MB**（多次启动波动 ±10MB），用户态 PSS 只有 19–20MB。

**待拍板**：要进 260MB 必须动内核或换底座（见 `MEMORY-BUDGET.md` 第五节）。
纯关服务实测只省 1MB，不值得。

## B3. A/B 回滚：systemd-boot boot-counting 在本镜像不生效（需要换方案）

**做了什么**：`ROLLBACK_DRILL=1 bash build-image.sh` 会生成两条 boot-counting 条目
（`+3-0-slot-a.conf` 正常 / `+3-0-slot-b.conf` 故意 `root=/dev/vda9`），
`loader.conf` 默认先试 B；`rollback-drill.sh` 连跑 4 次 QEMU 并检查是否回落 A。

**结果（FAIL）**：

```text
boot=1..4 全部 login=no，serial 都停在
  ALERT! /dev/vda9 does not exist. Dropping to a shell!   (initramfs)
事后读 ESP：+3-0-slot-a.conf / +3-0-slot-b.conf 文件名里的计数**没有递减**
```

**结论**：本镜像里的 systemd-boot 255 没有执行 boot counting 的递减（写 ESP 或校验条件不满足），
所以"连续 3 次失败自动回滚"用 systemd-boot 原生机制**落不了地**。

**两条替代路线（需要选）**：

- **A. GRUB + grubenv 计数**（推荐）：Fedora/OpenShift 的 A/B 就是这么做的，
  `boot_success=0` + `boot_counter=N`，三次失败后 `set default` 回旧槽。
  代价：要把 systemd-boot 换成 GRUB（EFI 下 `grubx64.efi` + grub.cfg），改动集中在镜像构建。
- **B. 两份 root 分区 + 自研看门狗**：默认槽写死在 loader 里，靠"上次启动成功标记"文件切换；
  问题是失败在 initramfs 阶段时没人能改下次默认槽，必须配合 GRUB 之类的脚本能力。

产物与脚本都在仓库（`rollback-drill.sh`、`inspect-drill-esp.sh`），镜像里的演练布局由
`ROLLBACK_DRILL=1` 触发，不影响主线。

## B5. AGPL / GPL 依赖的对外分发合规

**背景**：Phase 2/3 的候选里混有 copyleft 组件（清单与许可证见 [`ARCH-CANDIDATES.md`](ARCH-CANDIDATES.md)）：

| 组件 | 许可 | 用途 | 触发条件 |
| --- | --- | --- | --- |
| Lightpanda | AGPL-3.0 | 省内存的 headless 引擎（待 spike） | 对外提供网络服务 → 需开源相应修改 |
| RustDesk | AGPL-3.0 | 远程桌面画面层 | 同上 |
| Sunshine | GPL-3.0 | 低延迟串流（备选） | 分发二进制需提供源码 |
| niri | GPL-3.0 | **仅阅读源码**，不引入 | 抄代码即传染 |

**结论/约束**：

1. 产品**自身开源**（Apache-2.0）时，随附 copyleft 组件不构成额外负担，只需保留许可证与 NOTICE。
2. 若将来**闭源分发**：只能以**独立二进制 / 独立包**随附（独立进程、不静态链接、不修改源码），
   并在 `NOTICE` 写明来源与许可证原文链接；**不得**把它们的代码链进我们的二进制。
3. AGPL 的"网络服务"条款：若我们把 Lightpanda 包装成对外服务（而不是本地随附），
   必须开源对该组件的修改。**当前设计不涉及对外服务**，风险为零。
4. 任何新引入的 copyleft 依赖，必须先在 `ARCH-CANDIDATES.md` 登记，再进代码。
5. 合成器只用 Smithay(MIT)；niri 只读不抄——这条在 code review 里按"来源可疑代码"检查。

## B6. 已知技术债

1. `ai-fused` 单进程 PSS 在该 guest 内核读 0（`smaps_rollup` 行为），用 RSS+cgroup 交叉验证。
2. firmware/loader 启动耗时在 OVMF 下不可得（口径已确认）。
3. dsh 1.3GB node_modules → 镜像 2.1GB；Phase 2 做 headless 瘦身。
