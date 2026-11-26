# RFC v1.1 → 实测后的路线偏离清单

生成时间：2026-11-25
用途：把「原始规格书（RFC v1.1）写的东西」与「因为实测数据而改掉的路线」逐条对照，供外部评审。
每条只写：RFC 原文写了什么 / 实测发现了什么 / 现在改成什么 / 证据在哪 / 状态。

约定：
- **已完成**：已落地并有机器可查的证据
- **已定**：决策已拍板，实现待排期
- **待验证**：有初步数据，但样本不足，不作定论

---

## D1. L0 底座：Fedora bootc → 先用 Ubuntu（debootstrap）

- **RFC**：§10.2 推荐 L0 用 Fedora `bootc`（OCI 镜像 + A/B 原子更新）；§2.2/§3.3 也按 bootc 生态设计。
- **实测**：`quay.io/fedora/fedora-bootc:41` + bootc 1.8.0 能完整走通「拉镜像 → install to-disk → QEMU/OVMF 引导 → login」。但：
  - 镜像拉取约 **50 分钟**（998MB 层，quay 多次断点续传）；
  - `bootc install to-disk` 首跑 125s、二次 52s；
  - 起机到 login **4–5s**（同环境 Ubuntu 底座 2.1s）；
  - 引导需要 `--generic-image` 才能被全新 NVRAM 找到；串口必须安装时打 `console=ttyS0`；
  - **A/B 切换与回滚未测**（需第二个 image ref，每次约 1GB）。
- **现在**：Phase 1/2 用 **Ubuntu + debootstrap + FROM scratch + GPT(ESP+root)**，引导自建；bootc 留到 Phase 2 后再评估。
- **证据**：`/srv/ai-host-os/bootc-spike/CONCLUSION.md`（不进 git）
- **状态**：已定

## D2. A/B 回滚：systemd-boot boot-counting → GRUB + grubenv

- **RFC**：§3.3「Boot-Counting 启动计数看门狗，连续 3 次启动失败自动切回」。
- **实测**：systemd-boot 255 的 boot counting 在本镜像**不生效**——做了 `+3-0-slot-a` / `+3-0-slot-b` 条目、默认先试 B，连跑 4 次 QEMU，条目名始终 `+3-0`（计数一次没减），全部停在 initramfs（`ALERT! /dev/vda9 does not exist`）。
- **现在**：GRUB + `grubenv`（`boot_success` / `boot_counter`，字符串比较不依赖 GRUB 算术）。实测 3 次启动：`B(失败) → B(失败) → A(成功)`，回滚后 `boot_success=1 / boot_counter=-1`；反向断言（B 正常时）不误回滚。
- **证据**：`out/rollback-20261125T034841/rollback.json`
- **状态**：已完成

## D3. 内存四态中的 Frozen-Throttled → 三态（冻结不承担内存回收）

- **RFC**：§5.2 四态生命周期，`Frozen-Throttled` 预期「~15–25MB（zram 压）」。
- **实测**：
  - CDP `Page.setWebLifecycleState(frozen)` **20/20 成功，但内存 -99 ~ +5MB**，无收益；
  - `cgroup.freeze=1` 无法按空间使用：Chromium 渲染进程按 **site-instance** 分配，同站点多 context 共用 renderer，cgroup 只能冻整棵进程树；要按空间冻结就必须每空间一个 Chromium 实例（+50–80MB/实例），违背「单共享底座」；
  - 真正有效的是**驱逐**：销毁 context 释放 **396–705MB**，重建 **3.0s**（三次一致）。
- **现在**：内存回收只用**驱逐**；`Frozen` 若保留只表示 CPU/timer 节流（降发热），不承诺省内存；内存态改 **三态** `Active-Visible / Warm-Headless / Evicted`；「10–15 冻结」改写为「10–15 个可驱逐空间（重建 3s）」。契约已同步（schema 里 `active-visible|warm-headless|evicted`）。
- **证据**：`docs/spikes/browser-memory.md`、`metrics.json.browser_spike.freeze_saved_mb`
- **状态**：已完成

## D4. 单空间增量假设 35–60MB → 实测更低（但样本有限）

- **RFC**：§1.3「单个无头 AI BrowserContext 增量 ~35–60MB」。
- **实测**（PSS 记账，20 context 并发，三次运行）：

  | 样本 | DOM/资源 | per-space PSS |
  | --- | --- | --- |
  | excalidraw.com（公开，画布/JS） | 324 nodes / 9 resources | 16.7MB |
  | app.diagrams.net（公开，JS） | 35 nodes / 4 resources | 15.6MB |
  | 本地合成压力页 | 5022 nodes / resources=0 | 15.4MB |

  20 空间总增量 409–735MB，4GB 机未 OOM。
- **现在**：**不改 KPI 承诺**（仍 2–4 活跃 + 10–15 可驱逐）。内存侧余量记为「理论上限远高于承诺」，把瓶颈重新识别为 **CPU**（QEMU 2 vCPU；真机 N100 4 核）。
- **证据**：`docs/spikes/browser-memory.md`
- **状态**：待验证（合成压力页 `resources=0`，还不是「资源重型」上限；真实登录态 SPA 按决定不做）

## D5. 空载内存「≤280MB」单点指标 → 分布门槛

- **RFC**：§1.3「无头/点阵看板态空载 ≤280MB，`free -m` 实测」。
- **实测**：单次采样波动大；5 次冷启分布
  - 优化前 `[257, 261, 271, 273, 287]` p50=271.0 / p95=284.2
  - 优化后 `[264, 266, 270, 272, 273]` p50=270.0 / p95=272.8
  - 用户态 PSS 合计仅 ~20MB，**内核 ~110MB 不可回收**是主因。
- **现在**：门槛改 **p50 ≤ 270 / p95 ≤ 285**；文档里把 RFC 的「≤280MB」标注为**典型值（p50）**并附分布与原因；同时拒绝自编译内核（见 D6）。
- **证据**：`out/memdist-*/distribution.json`、`docs/BLOCKERS.md` B7
- **状态**：已完成

## D6. 「自编译内核省 30–50MB」被否决（立项边界）

- **RFC**：§1.2 非目标第 1 条「不自研 Linux 内核与硬件驱动，全部复用 Linux 主线内核」。
- **实测/评估**：内存压力主要来自内核 ~110MB；自编译精简内核可省 30–50MB，但违反上述非目标，且后续维护成本高。
- **现在**：不做；内存优化只走用户态与配置层（journald 上限、去 resolved 等）。
- **证据**：`docs/BLOCKERS.md` B7
- **状态**：已定

## D7. dsh「单守护进程常驻」→ 4GB 机型 supervisor + 按需 fork

- **RFC**：§6.1「装配为单一常驻守护进程 `dsh-daemon`」。
- **实测**：
  - npm 上的 `deepseek-harness` 是 0.0.1 占名包；真包是 `@deepseek-ai/dsh@0.2.2-rc.5`（engines `node >=24.9.0`）；
  - dsh 单进程峰值 **RSS 328MB**；若常驻，总 used 400–600MB，**280MB 红线必破**；
  - 按需 fork 实测：每任务 **3.5s**、峰值 310–338MB、supervisor 常驻 **3MB**、3/3 任务无泄漏。
- **现在（外部评审后修订）**：**Scale-to-Zero 单实例模式**——
  - supervisor 常驻（实测 3MB），空闲时**不持有 dsh 进程**；
  - 有任务时拉起**单个** dsh 实例，由它内部处理并发（不再多任务各 fork 一个，避免同时多份 328MB 撑爆 4GB）；
  - 全部空闲 N 分钟后 dsh 自动退出，内存归还（328MB 释放）；
  - 8GB 机型可配置为常驻（单独记账 400–600MB）；
  - CI 用本地 **mock provider**（Anthropic Messages 假端点）验链路，不引入真 API key。
  - 门槛口径补充：280MB 只约束**空闲稳态**；任务执行期与"暖态"单独记 `used_with_dsh_mb`，并要求"空闲 N 分钟后回落到 ≤285MB"可测。
- **证据**：`metrics.json.dsh_tasks / dsh_supervisor`、`docs/BLOCKERS.md` B1
- **状态**：已完成

## D8. 保留 systemd-resolved → 移除（省 5MB）

- **RFC**：§3.1 包清单保留 `systemd-networkd` + `systemd-resolved`。
- **实测**：移除 resolved、DNS 直接写 `/etc/resolv.conf`（指向 QEMU slirp 的 10.0.2.3）后 **省 ~5MB**，且少一个常驻单元；出网探针全绿。
- **附带的真 bug**：`/etc/resolv.conf` 在 provisioned rootfs 里是指向 `/run/...` 的**悬空符号链接**，构建时写进 tmpfs，开机为空 → DNS 全断。修法：先删链接再落真实文件。
- **现在（外部评审后修订）**：QEMU 阶段保留静态 `/etc/resolv.conf`；但**明确标记**：真机 + Tailscale MagicDNS 联调阶段允许恢复 `systemd-resolved`——不为省 5MB 牺牲 Wi-Fi/DHCP/Tailscale 的稳定性。恢复条件（真机带 Wi-Fi、需要 MagicDNS 解析）与回退步骤写进 RUN-LOCAL/真机文档。
- **证据**：`tools/qemu-ci/net-probe.sh`、`metrics.json.net_probe`
- **状态**：已完成

## D9. 裁剪 linux-modules-extra「省内存」→ 实测无效（只省磁盘）

- **预期**：裁掉非白名单模块以降低内存（探索项）。
- **实测**：模块数 48 → 35，**内存无变化**（未加载的模块只占磁盘）。
- **现在**：裁剪保留（省镜像体积），不再把它计入内存收益。
- **状态**：已验证无效（记录在案，避免重复尝试）

## D10. journald 32MB 上限 / 关 tty2–6 → 收益为 0（本来就满足）

- **RFC**：§3.1「journald 内存日志 ≤32MB」；精简 getty。
- **实测**：journald 磁盘占用 8.0MB、RSS 8MB（本就在限内）；`getty@tty2–6` 本来就没启用（`getty_running=0`）。
- **现在**：配置落实并保留，但**收益记为 0**（不做「已优化」的虚假汇报）。
- **证据**：`docs/BLOCKERS.md` B7
- **状态**：已验证无收益

## D11. 液态指针：二阶弹簧 + metaball 吸附 → 命中/视觉分离 + 形态驱动精确模式

- **RFC**：§7.3「二阶弹簧阻尼追踪 + SDF 拉伸 + Metaball `smin` 磁吸融化 + 悬停控件边缘吸附」。
- **补充输入**：用户给出交互规格（高速伸展 / 低速吸附 / 进入包裹 / 密集分裂；三条硬要求：命中一致、精确操作自动回退、跟手性），并明确不考虑 Android 路线。
- **技术核实**：
  - Smithay 确有 `src/wayland/cursor_shape.rs`（`wp_cursor_shape_v1` 可用）→ 可用光标形态直接判定精确模式，不必猜控件；
  - **Wayland 合成器拿不到控件几何**（只知道窗口），所以「吸附/包裹」需要几何数据源；原设计列了三档（CDP → AT-SPI2 → 无几何）。
- **现在（外部评审后修订）**：第一原则「命中层与视觉层彻底分离」（命中永远用 libinput 原始坐标，液态只在独立 cursor pass 绘制）；五态机保留；**几何只做两档，砍掉 AT-SPI2**：
  - A 档：自家 UI / 自家浏览器池（CDP 取 DOM 包围盒）；
  - B 档：普通第三方窗口 → **纯速度形变，不做吸附/包裹**（不读无障碍树）。
  - 理由：AT-SPI2 覆盖率与延迟都要实测投入，且只能覆盖部分 toolkit；v1 先不做，留作 v2 可选增强（不是必达）。
  - metaball 磁吸降级为 v2 增强项，不是第一版必达。
- **证据**：`docs/specs/LIQUID-CURSOR.md`、`docs/PLAN-day1-5.md` Phase 3 DoD
- **状态**：已定（未实现）

## D12. 浏览器控制层：Playwright / ego-lite → 裸 CDP 为主

- **RFC**：§5 提「吸收 ego-lite 与 agenticbrowser 的提速理念」，未明确控制层。
- **实测**：全程**裸 CDP**（无 Playwright 运行时）已跑通 20 context 创建、冻结、驱逐、重建、AX 树取样；少一层 Node 依赖、内存更省、生命周期控制更直接。
- **现在**：控制层用**裸 CDP**；Playwright 仅做测试对照；ego-lite（MIT，登录态共享）留 Phase 2 spike 评估。
- **状态**：已定

## D13. QEMU-CI 增加「guest 出网」前置断言（增项，非偏离）

- **起因**：一次 spike 的样本全是 `chrome-error://`，原因是 guest DNS 断了，而 CI 没检查出网，静默产出了无效数字。
- **现在**：`net-probe.sh` 作为 CI 前置硬断言（resolv.conf / 路由 / getent / nslookup / curl IP / curl 域名），不通直接 fail；spike 样本再加一层「URL 必须 http(s) 且 resources>0」的有效性断言。
- **证据**：`tools/qemu-ci/net-probe.sh`、`metrics.json.net_probe`
- **状态**：已完成

---

## 尚未验证、可能还要改的（提前列出，避免以后被动）

1. **资源重型上限样本**：合成压力页 `resources=0`，需补 ≥20 张真图 / JS bundle / 2MB JSON 后再测 per-space PSS。**（评审后升为最高优先）**
2. **按域名 Cookie 隔离（Phase 2 优先项）**：白名单外零泄漏 + 登录态可用率 ≥90%。
3. ~~Lightpanda / Servo 省内存轨~~ —— **评审后取消**：不做基准、不引入第三条引擎轨。
4. **AT-SPI2 覆盖率与延迟** —— **评审后从 v1 移除**，降为 v2 可选增强。
5. ~~11.5MB 级用户态内存优化~~ —— **评审后停止**：收益太小，不再投入。
6. **真机烤机**：全部数据来自 QEMU/KVM，真实老笔记本/迷你主机未上。
7. **dsh Scale-to-Zero 的空闲回收**：需实测"任务结束 N 分钟后 used 回落到 ≤285MB"。N 待定。

---

## 外部评审修订记录（2026-11-25）

外部评审（Gemini）已过，**D1 / D2 / D3 / D5 / D6 / D12 / D13 全部确认**。四条修订决议：

| 编号 | 原方案 | 修订后 |
| --- | --- | --- |
| D7 | 每任务 fork 一个 dsh（3.5s/任务） | **Scale-to-Zero 单实例**：supervisor 3MB 常驻，有任务时拉起**一个** dsh 处理并发；全空闲 N 分钟后退出、释放 328MB。避免多任务并发撑爆 4GB |
| D8 | 移除 systemd-resolved | QEMU 阶段保持静态 resolv.conf；**真机 + Tailscale MagicDNS 联调时允许恢复 resolved**，不为 5MB 牺牲 Wi-Fi/DHCP/Tailscale 稳定性 |
| D11 | 三档几何（CDP / AT-SPI2 / 无形变） | **砍掉 AT-SPI2**：v1 两档——自家 UI/CDP 几何 + 第三方窗口纯形变；AT-SPI2 降为 v2 可选增强 |
| 范围 | Lightpanda / Servo 第三条引擎轨；继续抠 11.5MB 级用户态内存 | **两条都停**。下一步优先：① 资源重型压力页 PSS 测试 ② Phase 2 按域名 Cookie 隔离 |

---

## D14. 新增：文件管理子系统（RFC §4 未覆盖）

- **RFC**：§4 只定义 /ai/* 虚拟目录树，没有"AI 往哪写文件"的规范，也没有配额、TTL、去重、备份策略。
- **问题**：AI 会无限制建目录、cp -r 做全量备份，磁盘不可控。
- **现在**：新增 docs/specs/FILE-MANAGEMENT.md 定死四区模型（/ai 接口区、/work/<task> 唯一自由写区、/var/lib/ai-host 状态区、/artifacts 内容寻址区）+ FUSE 层强制配额/深度/命名 + 快照代替复制 + CAS 去重 + 磁盘水位阀门。
- **偏移**：RFC §3.1 的 ext4 布局在 Phase 3 改为 btrfs subvolume（qgroup 配额、zstd 压缩、O(1) 快照）。
- **状态**：已定（契约与实现待落，见该文件 §11）

## D15. 新增：桌面 shell = 本地 HTML + Chromium kiosk（不是合成器自绘）

- **RFC**：§2.3/§6 假设桌面由一个自研合成器直接绘制（窗口、面板、看板都在合成器里画）。
- **实测/权衡**：自研 UI 渲染等于重写浏览器排版引擎；而浏览器池 + CDP 栈已经能用（三态、Cookie 隔离、快照），
  AI 也天然能改 DOM。合成器只做窗口管理、输入路由、液态指针几何与 DRM 合成。
- **现在**：**桌面 shell = 本地 HTML/CSS/JS 单页，跑在 Chromium kiosk**；零 UI 框架（无 React/Vue/构建链）。
  落地形态选 **本地只读 HTTP（127.0.0.1 随机端口 + 每次启动生成的 token，0600 文件传递）**，
  由 ai-fused 进程内提供静态服务、只暴露 `/usr/share/ai-host/ui/` 白名单；不用 `file://` + preload：
  file:// 的 origin 是 opaque，CSP 语义受限，preload 又多一个 Chromium 侧可注入面。
- **代价（已登记）**：内存 +30MB 级（页面 + 渲染进程，计入 ai-ui.slice）；启动多几百 ms（首屏必须有静态骨架）；
  必须做 CSP 与本地资源隔离（禁外部资源/eval/远程字体）。
- **证据**：`docs/specs/DESKTOP-UI.md`（v1 九节规范，§5 决策与二选一评估）
- **状态**：已定（实现待排期）

## D16. 新增：btrfs 只用于数据卷，root 保持 ext4

- **RFC**：§3.1 建议根分区用 btrfs（qgroup 配额、zstd 压缩、subvolume 快照）。
- **理由（拍板）**：root 切 btrfs 会把 **GRUB + A/B 槽回滚链** 一起拖进重验。
  当前最硬的稳定性保证是「坏槽自动回落到好槽」（实测 `B,B,A` + grubenv 收口），
  不拿它换压缩率。
- **现在**：root 保持 **ext4 + GRUB A/B**；btrfs 只做**独立数据盘**（QEMU 第二块稀疏盘 8GB），
  子卷 `@state`→`/var/lib/ai-host`、`@work`→`/var/lib/ai-host/work`（FUSE /work 闸门覆盖在其上）、
  `@artifacts`→`/artifacts`；挂载参数 `noatime,compress=zstd:1,space_cache=v2`；
  qgroup 上限 `@work` 2GB / `@artifacts` 4GB，水位仍按 80% 只读 / 90% 停任务。
- **metadata profile**：`mkfs.btrfs -m single -d single`。单盘上 DUP 不是冗余——同一块物理盘写两份，
  盘坏时两份一起丢，只白占一倍元数据空间。实测 20,000 个 100B 小文件：`Used` 21.46MB → 10.65MB（省 50.4%）。
  **将来上多盘 / RAID1 时改回 DUP/RAID1**（这是有意的取舍，不是疏忽）。
- **不做**：root 切 btrfs、Phase 3 合成器、远程访问。
- **状态**：已定（本轮实现）

## D17. 冷启空载门槛上调到 p50≤295 / p95≤305（RFC 典型值 280 被 btrfs 数据卷顶破）

- **RFC**：§1.3 规定无头空载 `free -m used ≤ 280MB`（典型值口径）。
- **实测**：D 阶段把数据卷切到 btrfs（D16）后，7 次冷启 `[287,288,291,291,292,298,302]`
  **p50=291.0 / p95=300.8**，稳定越线 280。
- **A/B 实验（排除 qgroup）**：同镜像、同机器，只切 `AI_DATA_QGROUP` 开/关，各冷启 3 次取最小值：
  - A（qgroup 开，现状）：`[283, 291, 292]` p50=291.0
  - B（完全不开 quota enable + 不设 limit）：`[285, 290, 298]` p50=290.0
  - 差 ≈1MB（噪声级）→ **qgroup 不是主因**；成本来自 btrfs 内核模块本身
    （空间信息/元数据缓存/chunk 管理，Slab 25→32MB、SUnreclaim 21→27MB；用户态 PSS 仍 20MB）。
- **结论（(a) 上调门槛）**：`p50 ≤ 295 / p95 ≤ 305`，`ci.sh` 与 `mem-distribution.sh` 同步改；
  qgroup 保留（内存无差别，且它能兜住绕过 FUSE 的 backend 直写，实测 ENOSPC 有效）。
- **口径修正**：主 run 的 `used_cold_idle` 采样点与分布不是同一时刻（探针已在采样前起来），
  两者不可比 → 有 `distribution.json` 时不再用主 run 单点数字判门槛，只用分布。
- **可逆性（降级路径，明确写死）**：若将来 p50 超过 295，**自动降级回 ext4 数据卷 + tar 快照后端**
  （`AI_SNAPSHOT_BACKEND=tar` 已可切换；数据卷脚本的 qgroup/子卷是可选层，不阻塞开机）。
  不需要重新设计，只是换挂载/后端开关。这个决定因此是可逆让步，不是一次性放弃 280 门槛。
- **状态**：已定（本条必须与 RFC 原文差异一起对外说明，不能只改 CI 数字）

## D18. 显示栈：QEMU 无 GL，合成器 spike 结论是「软件 dumb buffer 可行、wlroots/Smithay 的 EGL 路径不可用」

- **RFC**：§6 要求 Phase 3 合成器在 DRM/KMS 上直接渲染桌面 shell。
- **实测**：
  - `-device virtio-gpu-pci` 下 DRM/KMS 正常（`/dev/dri/card0/1`、`renderD128`、`Virtual-1 connected`），
    直接写 `/dev/fb0`（1280×800×32）后 QMP 截图中心像素 = 写入色，**纯软件写屏可用**；
  - 但这台 QEMU **未编译 OpenGL**：`virtio-gpu-gl-pci` 报 `opengl is not available`，
    `gl=on` 属性不存在；guest 无 `virtio_gpu_dri.so`，EGL `DRI2: failed to create screen`；
  - `cage`（wlroots 0.17，DRM 后端只支持 GLES2）因此 `Failed to create DRM backend`，
    Chromium 进程能起但没有输出，截图全黑；
  - Smithay 的 DRM 合成器默认同样走 GBM+EGL，未能在本次 spike 内跑通（pixman renderer 未验证）。
- **现在**：图形路径独立 VM `tools/qemu-ci/display-spike.sh`（不碰无头 CI）；
  软件合成路径用 `tools/qemu-ci/display-software-probe.py` 验证（纯色 + 点阵文字上屏）。
- **修正（2026-11-25 晚）**：`WLR_RENDERER=pixman` + `WLR_DRM_DEVICES=/dev/dri/card0` 下
  **cage + Chromium 已能把我们的桌面 shell 页面上屏**（截图 `disp-C-cage-pixman.png`）。
  所以「无 GL」不阻塞上屏，只阻塞 GL 加速路径；裁决定性为**环境缺陷，不是架构缺陷**。
- **回退条件**：① 宿主 QEMU 带 OpenGL/virgl 后重跑 cage 与 Smithay（优先，验证 GL 路径）；
  ② 拿不到 GL 时用 wlroots pixman 渲染器过渡（已实测可用），自研合成器亦走纯软件。
- **真机要求**：真机有 GPU，GL/virgl 路径**必须重跑**，不能拿 QEMU 的软件渲染结果当最终结论。
- **证据**：`docs/spikes/display.md`、`docs/evidence/disp-{A,B,C}-*.png`
- **状态**：已定（spike 结论，不含成品实现）

## D19. 默认中文字体改用 OPPO Sans 4.0（许可约束：不可修改、可撤销、需显著声明）

- **决定**：默认中文族 = **OPPO Sans 4.0**（可变字重 TTF 一个文件覆盖 100–700），
  fontconfig 层把 `sans-serif` 与 `lang=zh` 的偏好指向它。
- **许可硬约束（已核对官方许可证原文）**：
  - 允许随软件免费商用、嵌入、捆绑、再分发；**不允许单独分发/售卖字体**；
  - **禁止任何修改，包括子集化**（原文 "YOU may not make any modifications to OPPO Sans Fonts
    or any of their individual components"）→ 镜像里放**原样未修改**的 TTF，
    仓库内 sha256 = `6c7d5864c661516e1f400d9f21e4297f2e2a0719909691e29607cc4ef484a9f4` 作为「未修改」证据；
  - **必须**在软件内显著声明使用了 OPPO Sans，并保留许可证全文 → `docs/THIRD-PARTY.md`
    + `os-image/fonts/oppo-sans/OPPO Sans 4.0 License Notice.txt`；
  - 许可证是 **revocable（可撤销）**：因此**不能成为唯一字体依赖**。
- **回退设计**：保留 OFL-1.1 的 **Noto Sans CJK SC 子集**（3.1MB，允许子集）作为回退，
  fontconfig 偏好链 `OPPO Sans 4.0 → Noto Sans CJK SC → sans-serif`；
  若 OPPO 许可被撤销，删除 `os-image/fonts/oppo-sans/` 与对应 conf 行即可，中文显示不受影响。
- **落地**：`os-image/fonts/oppo-sans/`（原样 TTF + 许可）、`os-image/fonts/99-ai-host-fonts.conf`、
  Containerfile 中 `fc-cache`、`docs/THIRD-PARTY.md`。
- **状态**：已定（本轮实现）
