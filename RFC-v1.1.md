# **极简 AI 主机 OS（AI-Native Minimal OS）详细架构与立项设计规格书**

**文档性质**：工程级立项与系统架构规格书（RFC v1.1）**目标形态**：极致轻量化、开源、以 AI 为第一驱动力的 Linux 操作系统核心场景：将 4GB–8GB 内存的闲置旧笔记本或千元迷你主机，改造成 24 小时在线、可并行执行多个 AI 任务的个人 AI 工作站

# **1\. 产品定位、边界与量化指标**

## **1.1 目标用户与核心痛点**

本系统不试图替代普通大众的 Windows/macOS 日常主力机，而是切入重度 AI 工作流用户、独立开发者、自动化极客与一人公司的"第二台专属 AI 主机"：

* **痛点 1（资源爆炸）**：传统桌面系统为单人交互设计，开机即占 1.5GB–3GB 内存；并发运行多个 AI 浏览器实例时，16GB 内存也极易耗尽。  
* **痛点 2（人机抢焦点）**：在主力机上跑 AI 网页自动化时，弹窗与光标会不断打断人类正常工作。  
* **痛点 3（外挂式架构脆弱）**：纯靠截图视觉识别的桌面 Agent 延迟高、费 Token、易误点；缺少系统级权限隔离与状态回放。  
* **痛点 4（远程访问门槛）**：家庭闲置主机普遍无公网 IPv4，普通用户难以零成本在外面随时指挥家里的机器干活。

## **1.2 核心非目标（明确不做清单，防止范围失控）**

为保证 1–2 名掌舵者 \+ 多 AI Coding Agent 在可控周期内落地，第一阶段明确**不做**：

1. **不自研 Linux 内核与硬件驱动**：全部复用 Linux 主线内核与标准固件，首批仅承诺 Intel/AMD 核显及主线网卡驱动良好的老硬件，不承诺老旧 NVIDIA 独显与冷门指纹/外设。  
2. **不自研浏览器排版引擎**：基于标准开源 Chromium，通过进程共享、无头渲染与 `cgroups` 压榨性能，不魔改 Blink/V8 C++ 源码。  
3. **不做 3A 游戏兼容与 Wine/Proton 中心**：保持系统纯粹为 AI 工作站服务。  
4. **不做传统应用生态全家桶**：不内置办公套件、打印服务、应用商店或完整 GNOME/KDE 桌面。

## **1.3 核心性能与资源量化目标（KPI）**

| 指标项 | 4GB 内存老机目标 | 8GB 内存老机目标 | 验收方式 |
| :---- | :---- | :---- | :---- |
| **冷启动到服务就绪** | \<= 5 秒（SSD） | \<= 4 秒（SSD） | `systemd-analyze` 真机实测 |
| **无头/点阵看板态空载内存** | \<= 280 MB | \<= 300 MB | `free -m`（含内核+Init+FUSE+dsh） |
| **交互态（含合成器+液态鼠标）内存** | \<= 420 MB | \<= 450 MB | `smem` 统计 PSS 总和 |
| **单共享 Chromium 底座进程开销** | \~180–240 MB | \~180–240 MB | 含 Browser \+ GPU/Network 共享进程 |
| **单个无头 AI BrowserContext 增量** | \~35–60 MB（含 zram 压缩） | \~40–70 MB | 实测并发打开常见 Web 应用 |
| **稳定常驻与并发浏览器空间数** | **2–4 个活跃（Warm-Headless）+ 10–15 个冻结（Frozen）**（总计 12–19 个） | **6–10 个活跃（Warm-Headless）+ 25–40 个冻结（Frozen）**（总计 30–50 个） | 连续运行 12 小时无 OOM 崩溃（含典型重型 SPA 站点负载） |
| **点阵看板态（Ambient）GPU 负载** | \< 2%（1–2 FPS / 事件重绘） | \< 1% | `intel_gpu_top` / `radeontop` |

# **2\. 总体系统架构与代码仓库规划**

## **2.1 五层解耦架构**

t  
\+-------------------------------------------------------------------------+  
\| L4 智能体大脑层: DeepSeek Harness (dsh) — 单守护进程 / Cordis 插件架构      \|  
\|    \[dsh-plugin-fuse-os\]  \[dsh-plugin-browser-pool\]  \[dsh-plugin-im\]     \|  
\+------------------------------------+------------------------------------+  
\| 仅通过标准文件读写 & 本地 Socket 契约通信  
\+------------------------------------v------------------------------------+  
\| L3 视觉与交互层: 极简 Wayland 合成器 (Rust / Smithay 或轻量 wlroots 裁剪)   \|  
\|    \- Active 态: 极简桌面 UI \+ 液态鼠标 (GLSL Shader) \+ 前台按需窗口         \|  
\|    \- Ambient 态: 1-2 FPS 纯黑极简点阵任务看板 (直读 /ai/tasks/summary)     \|  
\|    \- Deep Idle 态: DPMS 熄屏 \+ 仅保网络心跳                               \|  
\+------------------------------------+------------------------------------+  
\| L2 并发执行与能力抽象层:                                                   \|  
\|    \- FUSE 文件系统守护进程 (ai-fused) \-\> 挂载 /ai/\* 虚拟目录树             \|  
\|    \- 共享进程多浏览器池 (ai-browserd) \-\> 单 Chromium \+ 多 Context \+ CDP    \|  
\+------------------------------------+------------------------------------+  
\| L1 零成本远程互联层:                                                      \|  
\|    \- IM 出站长连接网关 (飞书/钉钉/Telegram/Discord)                        \|  
\|    \- Tailscale (WireGuard P2P) \+ IPv6 DDNS / Cloudflare Tunnel 兜底      \|  
\+------------------------------------+------------------------------------+  
\| L0 极简不可变 Linux 底座:                                                 \|  
\|    \- 主线 Kernel \+ 驱动/固件 \+ 精简 systemd \+ cgroups v2 \+ zram (zstd)    \|  
\|    \- 只读根分区 \+ A/B 原子更新 \+ Boot-Counting 看门狗自动回滚              \|  
\+-------------------------------------------------------------------------+

````

### 2.2 推荐 Monorepo 代码仓库结构（约 1–3 万行核心自研代码）

```text
ai-host-os/
├── os-image/                  # L0: 极简不可变系统镜像构建（Containerfile / bootc / dracut）
│   ├── Containerfile          # 裁剪包清单、内核参数、systemd unit 精简
│   ├── sysctl.d/              # zram、swappiness、网络缓冲区调优
│   └── systemd/               # slice 限流配置与合盖不断网策略
├── crates/                    # L2 & L3 核心自研（统一 Rust，低内存、无 GC 停顿）
│   ├── ai-fused/              # FUSE 虚拟文件系统守护进程（挂载 /ai/*）
│   ├── ai-compositor/         # 极简 Wayland 合成器（Smithay 或轻量底座裁剪）
│   │   ├── liquid_cursor.glsl # 液态鼠标物理插值与 SDF/Metaball Shader
│   │   ├── dotmatrix_ui.rs    # 极简点阵字看板渲染器（内置 5x7/8x8 点阵字库）
│   │   └── power_fsm.rs       # 三段式睡眠状态机与 logind 合盖接管
│   └── ai-powerd/             # 电源、背光（DPMS）、cgroups v2 动态冻结调度器
├── services/                  # L1 & L2 业务胶水（TypeScript / Node.js）
│   ├── browser-pool/          # 共享 Chromium + CDP 多空间调度、Snapshot 压缩器
│   ├── dsh-plugins/           # DeepSeek Harness (Cordis) 专属插件包
│   │   ├── plugin-fuse-os/    # /ai/* 读写与分级审批钩子
│   │   ├── plugin-browser/    # 单轮多步网页动作执行器
│   │   └── plugin-im-bridge/  # 飞书/钉钉/Telegram/Discord 出站反连网关
│   └── desktop-shell/         # Active 态极简桌面 UI（轻量 HTML/WebView，休眠时可卸载）
└── tools/
    └── qemu-ci/               # AI Coding Agent 自验证闭环：构建镜像 -> QEMU 启动 -> 截屏/抓日志
````

# **3\. L0 极简 Linux 底座与老硬件内存压榨方案**

## **3.1 精确裁剪清单（保留 vs 砍掉）**

| 分类 | 保留组件（精确到包/服务级） | 彻底砍掉的传统包袱 |
| :---- | :---- | :---- |
| **内核与驱动** | Linux 主线 LTS/Stable Kernel、`linux-firmware`（裁剪掉企业级光纤/InfiniBand 固件，保留主流 Intel/AMD GPU、Wi-Fi、蓝牙、音频） | 冗余服务器驱动、老旧外设内核模块 |
| **启动与进程** | 精简 `systemd`（或 `s6`）、`systemd-journald`（限制内存日志 \<= 32MB）、`systemd-logind` | `systemd-homed`、传统 SysVinit 兼容层、大量无关 timer |
| **内存与隔离** | `zram-generator`（zstd 算法）、`cgroups v2`、`fuse3`、`nftables` | 传统硬盘 Swap 分区（保护老笔记本 SSD/HDD 寿命并降低 IO 卡顿） |
| **网络与音频** | `systemd-networkd`、`systemd-resolved`、`iwd`（替代笨重的 NetworkManager \+ wpa\_supplicant）、精简 `PipeWire` | `NetworkManager`、`ModemManager`、`Avahi`（mDNS 广播）、`CUPS`（打印）、`BlueZ` 非必要组件 |
| **图形与桌面** | `Mesa`（Intel/AMD 开源驱动）、`libinput`、`libseat`、`Wayland` 基础库 | 整个 `GNOME`/`KDE`/`Xfce`、X11 Server、XWayland（可选按需加载）、文件全文索引（Tracker/Baloo）、应用商店、办公套件 |

## **3.2 4GB 老机子内存精确预算与 `cgroups v2` 分配**

为了在 4GB 物理内存的老机子上稳定并发跑多个 AI 浏览器空间，启用 **zram（容量设为物理内存的 100%，zstd 压缩比约 2.5x–3x，等效可用内存约 7GB–8GB）**，并通过 systemd 划分三棵 cgroups v2 资源树：

| cgroup Slice | 包含进程 | MemoryMin（保底） | MemoryHigh（软限触发压缩） | MemoryMax（硬限防拖死系统） | CPUWeight |
| :---- | :---- | :---- | :---- | :---- | :---- |
| `ai-core.slice` | `ai-fused`、`ai-powerd`、`dsh-daemon`、IM 网关、Tailscale | 256 MB | 512 MB | 800 MB | 200（最高优） |
| `ai-ui.slice` | `ai-compositor`（含液态鼠标/点阵看板）、前台 `desktop-shell` | 64 MB | 300 MB | 512 MB | 150 |
| `ai-browser.slice` | 共享 Chromium 主进程 \+ 各 `BrowserContext` 子组 | 128 MB | 2400 MB | 3000 MB | 80（后台让路） |

* **关键内核参数（`/etc/sysctl.d/99-ai-host.conf`）**：  
  * `vm.swappiness=120`（配合纯内存 `zram`，积极把闲置浏览器页压缩进 zram，把宝贵的未压缩 RAM 留给活跃任务与合成器）。  
  * `vm.vfs_cache_pressure=150`（加快回收不活跃的目录项/inode 缓存）。  
  * `vm.page-cluster=0`（zram 随机访问极快，关闭预读减少额外内存消耗）。

## **3.3 不可变底座与"改不坏"回滚机制**

借鉴 [Fedora Atomic Desktops / OSTree](https://docs.fedoraproject.org/en-US/atomic-desktops/updates-upgrades-rollbacks/) 与 [Universal Blue](https://universal-blue.org/) 的 `bootc` 镜像思路：

* 根文件系统 `/` 默认以只读方式挂载，所有用户数据、模型配置、浏览器登录态和日志存放在独立可写分区 `/var/lib/ai-host/`。  
* 系统升级采用 A/B 镜像原子切换，并启用 **Boot-Counting（启动计数看门狗）**：每次 OTA 更新后标记新镜像为 `tries=3`，只有在 `ai-fused`、`dsh-daemon` 和网络/显示服务全部健康就绪后才清除计数；若连续 3 次启动失败，引导程序自动切回上一个已知稳定的系统版本。

# **4\. L2 FUSE 文件驱动系统能力层（`/ai/*` 完整规范）**

FUSE 层（`ai-fused`）是整个操作系统的"神经中枢"，负责把底层硬件、任务调度、浏览器池与视觉状态全部抽象为标准文件。**任何 AI Agent 只需具备最基础的 `read`/`write` 能力即可控制系统，彻底消除对特定 Agent 框架的强绑定。**

## **4.1 完整虚拟目录树与接口协议**

```
/ai/
├── system/
│   ├── info                  # [RO] JSON: CPU/RAM/zram/温度/电池/硬件型号
│   ├── power                 # [RW, L2审批] 读: 当前态(active/ambient/deep_idle); 写: 切换状态或合盖策略
│   ├── network               # [RO] JSON: Wi-Fi、IPv6、Tailscale IP、IM 网关在线状态
│   └── clipboard             # [RW, L1] 系统剪贴板纯文本读写
├── tasks/
│   ├── summary               # [RO] JSON: 聚合摘要（供合成器点阵看板直读，支持 inotify 推送）
│   ├── new                   # [WO, L1] 写入任务 JSON 创建新任务，返回 task_id
│   └── <task_id>/
│       ├── status            # [RO] JSON: state(running/waiting_approval/done/failed), step, elapsed_sec
│       ├── log               # [RO] 流式追尾日志（支持 tail -f）
│       └── ctl               # [WO, L1] 写入 pause / resume / cancel / approve:<req_id>
├── browser/
│   ├── pool                  # [RO] JSON: 当前活跃空间数、总内存占用、可用配额
│   ├── new_space             # [WO, L1] 写入 profile/模式，返回 space_id 与租约 lease_id
│   └── spaces/<space_id>/
│       ├── meta              # [RO] JSON: url, title, mode(headless/visible/frozen), owner_task_id
│       ├── snapshot          # [RO] 高密度文本 DOM 快照（带短 Ref ID，极省 Token）
│       ├── action            # [WO, L1] 写入单轮多步 JSON 指令，阻塞/轮询返回执行结果
│       ├── result            # [RO] 最近一次 action 的结构化执行结果与报错详情
│       └── ctl               # [WO, L1] 写入 show(拉到前台人工接管) / hide / freeze / close
├── ui/
│   ├── cursor_state          # [WO, L1] 写入 idle/thinking/working/alert，驱动液态鼠标颜色与脉动
│   ├── notify                # [WO, L1] 写入通知 JSON（同时推送桌面浮层与 IM 机器人）
│   └── ambient_message       # [WO, L1] 写入一行极简点阵看板自定义提示语
└── audit/
    └── events.jsonl          # [RO] 只追加（append-only）的系统级操作审计日志
```

## **4.2 关键文件读写格式样例**

**1\. 点阵看板直读 `/ai/tasks/summary`（JSON）：**

```
{
  "power_mode": "ambient",
  "active_tasks": 4,
  "waiting_approval": 1,
  "browser_spaces": {"active": 4, "frozen": 8, "ram_mb": 412},
  "headline": [
    {"id": "t01", "label": "COMPETITOR_PRICE_SCAN", "step": "3/5", "elapsed_s": 42, "state": "running"},
    {"id": "t02", "label": "GITHUB_PR_TRIAGE", "step": "2/2", "elapsed_s": 19, "state": "waiting_approval"}
  ],
  "updated_at": 1795400200
}
```

**2\. AI 向 `/ai/browser/spaces/sp_01/action` 写入单轮多步指令：**

```
{
  "lease_id": "lease_9f2a",
  "steps": [
    {"op": "navigate", "url": "https://example.com/dashboard"},
    {"op": "wait", "selector_or_text": "Recent Orders", "timeout_ms": 5000},
    {"op": "fill", "ref": "e14", "value": "2026-11"},
    {"op": "click", "ref": "e18"},
    {"op": "snapshot", "max_tokens": 1200}
  ]
}
```

## **4.3 并发锁与三级安全权限模型**

* **空间租约锁（Lease Lock）**：每个 `space_id` 同一时间只能被一个 `task_id` 持有 `lease_id`（默认 TTL 60 秒，心跳自动续期）；若某 AI 进程异常崩溃，租约超时自动释放，防止死锁。  
* **三级权限闸门**：  
  * **L0（只读查询）**：所有状态读取、Snapshot、日志读取，默认无感放行。  
  * **L1（常规受控写入）**：创建浏览器空间、网页点击/填表、更新光标状态、发送通知，记录审计日志后放行。  
  * **L2（高危系统/敏感操作）**：关机/重启、修改网络配置、宿主机文件删除、网页提交付款/敏感账号变更——写入请求自动挂起，生成 `req_id` 并同步推送至桌面确认弹窗与手机 IM 审批卡片，获批后方可落盘执行。

# **5\. L2 共享进程极低负荷多浏览器池（`ai-browserd`）**

本模块彻底放弃逆向闭源客户端的弯路，直接吸收 MIT 开源项目 [citrolabs/ego-lite](https://github.com/citrolabs/ego-lite)（`ego-browser` 连接层）与 ego(lite) 官方开发者文档 的核心提速理念，并参考纯开源 Linux 方案 [opencue/agenticbrowser](https://github.com/opencue/agenticbrowser) 的标准 Chromium \+ CDP 架构，结合 Linux 系统级权限做深度减负。

## **5.1 共享底座启动策略**

系统仅维护 1 个主 Chromium 实例（通过本地 Unix Domain Socket 暴露 CDP，不监听公网端口），启动时裁掉一切非必要后台消耗：

* 禁用后台扩展自动更新、Chrome Sync、安全浏览遥测、内置 PDF 预加载、媒体预解码；  
* 开启 `--disable-background-timer-throttling` 仅对活跃 AI Context 生效，非活跃 Context 强制节流；  
* 通过 `Target.createBrowserContext` 为每个任务空间创建完全隔离的 Cookie/LocalStorage 沙箱，支持从用户本地已登录主 Profile 按域名最小权限克隆认证状态（Domain-scoped 写时复制，避免多 AI 互相污染或越权访问无关站点 Cookie）。

## **5.2 浏览器空间四态生命周期管理**

| 空间状态 | 触发条件 | 渲染与资源策略 | 预估内存增量 |
| :---- | :---- | :---- | :---- |
| **1\. `Active-Visible`（前台可见）** | 用户在桌面点开预览，或 AI 遇到验证码/2FA 请求人工接管 | 挂载到 Wayland 合成器窗口，开启正常 GPU 光栅化与输入事件 | \~90–140 MB |
| **2\. `Warm-Headless`（后台并发执行）** | AI 后台默认执行状态（4GB 机建议同时保持 2–4 个） | **关闭像素光栅化与动画帧**，仅保留 DOM/JS/网络；走 CDP 执行单轮多步脚本与文本 Snapshot | \~35–60 MB |
| **3\. `Frozen-Throttled`（挂起冻结）** | 空间闲置超过 60 秒或活跃配额满时按 LRU 降级 | 调用 CDP `Page.setLifecycleState(frozen)` \+ `cgroup.freeze=1`，内存页由 `zram` 自动压缩 | \~15–25 MB |
| **4\. `Evicted`（磁盘休眠）** | 闲置超过 15 分钟或触发 `MemoryHigh` 压力 | 仅持久化 URL、Cookie 与会话状态至加密本地 SQLite，销毁渲染进程；下次访问秒级重建 | \< 2 MB |

## **5.3 紧凑 Snapshot、风控缓解与人工无缝接管（Handoff）**

* **Snapshot 压缩器**：在页面内注入轻量 JS 探针，仅提取语义可见节点（按钮、输入框、链接、关键文本与 ARIA 角色），剥离冗余 `div` 嵌套与 CSS 样式，为每个可交互元素分配极短数字引用（如 `e1`、`e2`），单页快照体积控制在 500–1500 Tokens，比视觉截图模式快数倍且更稳定。  
* **同域并发限流与风控缓解**：在 `ai-browserd` 层维护按目标域名（eTLD+1）的并发队列与随机化请求间隔，防止多任务同时高频撞击同一站点触发风控封禁。  
* **人工无缝接管（Handoff，提前至 Phase 2 跑通）**：当 AI 检测到登录过期、人机验证或 2FA 弹窗时，自动调用 `/ai/browser/spaces/<id>/ctl` 切换为 `show` 并向手机 IM 推送带 Tailscale 一键直达链接的提醒；用户本地或远程点开完成验证后，一键交还 AI 继续执行。

# **6\. L4 DeepSeek Harness (`dsh`) 系统级大脑接入**

直接采用 MIT 协议开源的 [DeepSeek Harness (`dsh`)](https://github.com/deepseek-ai/deepseek-harness) 作为系统级默认智能体运行时。

## **6.1 架构适配设计**

根据 DeepSeek Harness 官方文档，其基于 Cordis 实现了"一切皆插件"，且不绑定 DeepSeek 模型（可自由切换 DeepSeek、OpenAI 兼容接口或局域网 Ollama）。系统层将其装配为单一常驻守护进程 `dsh-daemon`：

* **内置系统插件清单**：  
  1. `dsh-plugin-fuse-os`：将 `/ai/*` 目录封装为极简读写工具，并自动注入系统状态上下文（当前电源模式、剩余内存、活跃空间数）。  
  2. `dsh-plugin-browser-pool`：暴露 `space_open`、`space_exec_steps`、`space_snapshot`、`space_handoff` 四个高频原子工具。  
  3. `dsh-plugin-approval-gate`：挂载在 `dsh` 工具调用管道（Hooks & Approvals）中，拦截所有 L2 高危操作，将审批卡片同步路由到桌面 UI 和手机 IM。  
  4. `dsh-plugin-im-bridge`：把外部 IM 消息映射为 `dsh` 的会话输入，把 `dsh` 的阶段进度和最终结果回传给用户手机。  
* **多 AI 分开并行执行**：直接复用 `dsh` 内置的 `Spawn`、`Fork`、`parallel()` 与 `pipeline()` 编排原语。每个子 Agent 申请独立的 `space_id` 和 `task_id`，互不抢焦点、互不污染会话上下文，且全程写入只追加轨迹日志（Trajectory）供随时复盘与分叉重试。

## **6.2 防御性解耦与稳定性保障**

鉴于 [DeepSeek Harness 中文 README](https://github.com/deepseek-ai/deepseek-harness/blob/master/README.zh.md) 提示当前仍处于快速迭代的开发者预览阶段：

* **版本锁定与隔离**：系统镜像固定经过验证的 `dsh` 版本号，并通过独立 `systemd` 服务管理崩溃自动拉起（`Restart=on-failure`）。  
* **零状态强耦合**：所有长期任务状态、定时计划、浏览器登录态和审计日志全部保存在系统 `/var/lib/ai-host/` 与 FUSE 层，不依赖 `dsh` 内部私有数据结构，确保未来可无痛升级或替换为任意其他 Agent Harness。

# **7\. L3 极简合成器、三段式睡眠、点阵看板与液态鼠标**

放弃臃肿的传统桌面，构建极简 Wayland 合成器 `ai-compositor`。**工程落地策略采用两步拆解与务实选型**：鉴于 DRM/KMS 硬件兼容、高分屏缩放、中文输入法（IME）与 Chromium Wayland 客户端适配属于合成器深水区，优先评估基于 `Smithay` 最小官方模板或轻量 `wlroots` 系极简合成器（如 `cage` 类单焦点思路）进行裁剪改造，先在 1.5 周内稳住"基础窗口显示 \+ 合盖 DPMS \+ 中文输入法"，再叠加液态鼠标与点阵看板视觉动效，避免从零手搓导致进度失控。

## **7.1 三段式睡眠状态机（精确转换规范）**

t  
\[Active 交互态\]  \----(无键鼠输入 \>= 120s 且有活跃任务)----\>  \[Ambient 点阵看板态\]  
60Hz+ 完整 UI     \<---(键鼠移动 / 远程桌面连入: 400ms唤醒)---   1-2 FPS 点阵字, GPU\<2%  
\|                                                            \|  
\| (无任务且无操作 \>= 1800s)            (任务队列清空且空闲 \>= 1800s 或 合盖)  
v                                                            v  
\[Deep Idle 深度息屏态\] \<-------------------------------------------+  
DPMS 关闭背光, 仅保 IM/Tailscale 心跳  
(收到远程 IM 新任务 \-\> 后台静默执行或按配置点亮 Ambient 看板)

```

* **老笔记本合盖不断网策略**：在 `/etc/systemd/logind.conf.d/ai-host.conf` 中设置 `HandleLidSwitch=ignore` 与 `HandleLidSwitchExternalPower=ignore`，改由 `ai-powerd` 监听合盖事件——合盖时立即执行 `DPMS Off` 并卸载桌面 UI 渲染，保持 Wi-Fi、以太网、FUSE、`dsh` 与无头浏览器池 100% 持续在线。

### 7.2 极简点阵任务看板屏保（Ambient Mode）
* **零浏览器开销**：直接在 `ai-compositor` 内置渲染，不启动任何网页进程。
* **事件驱动重绘**：通过 Linux `inotify` 监听 `/ai/tasks/summary`，**仅当任务状态变化或每 1 秒更新一次呼吸点/耗时数字时重绘一帧**，其余时间合成器完全休眠，彻底消除老机子风扇啸叫。
* **极简视觉布局（纯黑底 `#000000` + 高对比点阵像素字 `#E8E8E8` / 告警琥珀色 `#FFB000`）**：
  * 顶部状态栏：主机名、当前时间、网络在线点（IM / Tailscale）、内存与温度简码（如 `RAM 1.4/4G  52C`）。
  * 中央主区：大号点阵数字显示并发任务数（如 `04 ACTIVE`），下方 3–5 行滚动/静态列出正在执行的任务名称、当前步数与耗时。
  * 底部提示栏：当存在 L2 待审批任务时，闪烁点阵提示 `1 ACTION REQUIRED - MOVE CURSOR OR CHECK PHONE`。

### 7.3 液态鼠标（Liquid Cursor）与唤醒动效
* **物理与 Shader 模型**：
  * 在合成器指针渲染层运行独立 GLSL Fragment Shader，使用**二阶弹簧阻尼模型**（刚度 `k`、阻尼 `c`）追踪真实硬件光标位置，产生跟手而不拖沓的微弹性尾迹。
  * 根据指针移动速度矢量动态拉伸 SDF（有向距离场）圆形轮廓，呈现水滴/液态金属质感；悬停在桌面核心控件边缘时触发轻量磁吸融化效果（Metaball 平滑并集 `smin`）。
  * 订阅 `/ai/ui/cursor_state`：空闲为纯白微光，AI 思考时呈柔和青色呼吸，等待审批时呈琥珀色脉冲。
* **点阵唤醒过渡（产品标志性名场面）**：在 Ambient 点阵看板态移动鼠标时，前 400ms 内先以液态光标为中心在黑底点阵上渲染一圈径向"液态融化扩散"遮罩，同时后台瞬时拉回桌面 UI 层完成无缝切换。

## 8. L1 零成本公网远程访问方案

坚持 **"项目方 0 服务器带宽成本 + 普通用户 0 费用开箱即用"** 原则，系统内置三层阶梯式网络向导：

| 层级 | 方案 | 成本与门槛 | 鉴权与安全机制 | 典型使用场景 |
| --- | --- | --- | --- | --- |
| **L1 默认层（日常主力）** | **IM 机器人出站反连**（飞书 / 钉钉 / Telegram / Discord） | **真·0 成本、0 域名、0 穿透** | 仅允许开机配对的指定 Owner User ID 下发指令；高危操作需二次点击审批卡片 | 外出时用手机发一句话派活、实时接收进度汇报、一键点同意/拒绝高危操作 |
| **L2 进阶层（看画面/接管）** | **P2P 虚拟组网**（内置 [Tailscale](https://tailscale.com/pricing) 一键扫码入网） | **个人永久免费**（[Personal 计划](https://tailscale.com/pricing) 支持最多 6 用户、无限设备） | 基于 WireGuard 端到端加密，仅限同一 Tailnet 内设备访问 | 需要远程打开 Web 控制台、实时观看桌面/浏览器画面、手动过登录验证码或传文件 |
| **L3 补充层（免客户端/极客）** | **原生 IPv6 DDNS / [Cloudflare Tunnel](https://www.cloudflare.com/plans/zero-trust-services/) / 自建 FRP** | 原生 IPv6 免费；[Cloudflare Zero Trust 免费版](https://www.cloudflare.com/plans/zero-trust-services/) 支持最多 50 用户 | 强制 HTTPS + 一次性 Token 或 Zero Trust 身份验证，绝不裸奔暴露 CDP 或 SSH 端口 | 临时用他人设备免装客户端访问，或接收外部自动化 Webhook 回调 |

* **弱网与断网自愈**：IM 网关与网络守护进程内置指数退避重连（1s → 2s → 5s → 30s 封顶）与 DNS 刷新检测，家庭宽带半夜重启光猫后自动无感恢复在线。

## 9. AI 辅助开发闭环与 12 周分阶段实施计划

本计划按 **"1–2 名系统掌舵者 + 无限 Token 多 AI Coding Agent 并行开发"** 的真实节奏设计，核心原则是**先建自动化自验证闭环，再放开 AI 并行狂飙**。

### 9.1 第一周必建：AI 自我验证闭环（QEMU-CI）
在写大量业务代码前，先用 3–5 天搭好 `tools/qemu-ci/`：
1. AI 提交代码后，自动触发 `Containerfile` 构建极简测试镜像。
2. 自动拉起 QEMU/KVM 虚拟机（模拟 4GB 内存 + 虚拟显卡 + 虚拟网络）。
3. 自动抓取开机耗时、`journald` 错误日志、`/ai/tasks/summary` 输出以及 Wayland 合成器截屏。
4. 将截屏与日志直接回传给 Coding Agent 自主排查修复，把人类精力聚焦在**架构边界把控、真机手感调优与砍需求**上。

### 9.2 12 周里程碑与验收标准（DoD）

| 阶段 | 周期 | 核心交付物 | 量化验收标准（DoD） |
| --- | --- | --- | --- |
| **Phase 1：骨架与闭环** | 第 1–2 周 | 极简 Linux 镜像构建脚本、QEMU 自动验证流水线、`ai-fused` 核心骨架、`dsh` 单守护进程跑通 | QEMU 4GB 虚拟机 5 秒内开机，无头空载内存 <= 280MB，`dsh` 可通过读写 `/ai/system/info` 完成交互 |
| **Phase 2：多浏览器、风控接管与远程通车** | 第 3–4 周 | `ai-browserd`（共享 Chromium + CDP + 紧凑 Snapshot + 单轮多步 + 同域限流）、`zram` + `cgroups` 压测、IM 机器人反连、Tailscale 集成与**验证码人工接管（Handoff）闭环** | 4GB 环境下稳定维持 2–4 个活跃 + 10+ 个冻结无头空间不 OOM；手机发飞书/Telegram 消息可驱动执行，遇到验证码可远程无缝接管并交还 |
| **Phase 3：极简合成器与视觉灵魂落地** | 第 5–7 周 | 前 1.5 周稳住 `ai-compositor` 基础窗口、DRM/KMS 兼容、合盖 DPMS 与中文 IME；后 1.5 周落地液态鼠标 Shader、极简点阵任务看板、三段式睡眠状态机与点阵唤醒动效 | 交互态 60Hz 丝滑运行，Chromium 前台窗口与中文输入正常；无人操作 2 分钟自动切点阵看板且 GPU 负载 < 2%，移动鼠标 400ms 内丝滑唤醒 |
| **Phase 4：老机子真机烤机打磨** | 第 8–10 周 | 在 2–3 台真实吃灰老笔记本/迷你主机上连续 7x24 小时烤机，修复合盖不断网、Wi-Fi 断线重连、高分屏缩放与 A/B 更新回滚 | 连续运行 7 天无死机/内存泄漏；合盖状态手机派活成功率 >= 95%；A/B 回滚演练 100% 成功 |
| **Phase 5：开源发布与冷启动** | 第 11–12 周 | 一键 U 盘烧录镜像、开箱 3 步向导、开发者插件文档、15 秒"吃灰老本变点阵 AI 主机 + 液态鼠标唤醒"演示视频 | 开源发布首版 Alpha，外部开发者可在 15 分钟内在一台旧笔记本上完成装机并跑通首个多 AI 并发任务 |

### 9.3 关键风险矩阵与工程对策

| 风险项 | 发生概率 | 影响程度 | 具体工程缓解措施 |
| --- | --- | --- | --- |
| **无限 Token 生成导致架构腐化** | 高 | 高 | 严格锁死 L2/L3/L4 之间的文件契约与 Socket 接口；每个模块单独建测试集，禁止跨层直接引用内部实现 |
| **Wayland 合成器硬件与输入法长尾延期** | 高 | 高 | 优先评估基于成熟极简合成器裁剪而非从零手写 DRM/IME；将"基础窗口稳定"与"液态鼠标/点阵动效"拆开交付，异常时自动降级纯无头模式保不失联 |
| **多空间并发触发目标站点风控/验证码** | 中 | 高 | 在 `ai-browserd` 内置同域并发限流队列，并将验证码人工接管（Handoff）提前到 Phase 2 与浏览器池一起跑通验证 |
| **老硬件图形/休眠长尾 Bug** | 中 | 高 | 首批白名单聚焦 Intel 8–12 代 / AMD Ryzen 核显常见机型；保留 Boot-Counting 看门狗自动回滚 |
| **DeepSeek Harness 上游破坏性更新** | 中 | 中 | 镜像锁死经验证的 `dsh` 版本；所有状态和能力留在 FUSE 层，插件层保持极薄胶水设计 |
| **AI 并发越权或误操作外部账号** | 中 | 高 | 强制 L2 高危审批挂起机制；所有浏览器与系统写入落盘 `/ai/audit/events.jsonl`；提供物理快捷键与 IM `/killall` 一键急停熔断 |

## 10. 安全边界、待拍板清单与 Day 1 启动指南

### 10.1 凭证静态加密与 Agent 隔离边界
为防止 AI 任务失控、提示词注入或设备物理丢失导致凭证泄露，系统在 `/var/lib/ai-host/` 层强制落地三条底线：
* **凭证静态加密**：模型 API Key、IM 机器人 Token、Tailscale Auth Key 及持久化浏览器会话库，默认通过 `systemd-creds`（优先绑定老机 TPM2，无 TPM 时使用本机派生密钥）加密存储，不以明文 JSON 散落在用户目录。
* **Agent 最小文件系统权限**：`dsh-daemon` 以独立低权限系统用户（如 `ai-agent`）运行，配合 `systemd` 沙箱指令（`ProtectSystem=strict`、`ProtectHome=yes`、`ReadWritePaths=/ai /var/lib/ai-host/workspaces`）与 `AppArmor`/`SELinux` 策略，默认禁止直接读取 `/var/lib/ai-host/secrets/` 及主浏览器原始 Cookie 文件。
* **按域名最小投影（Domain-scoped Clone）**：当任务申请借用主 Profile 登录态时，由 `ai-browserd` 按声明的目标域名白名单过滤并注入 Cookie，不把主浏览器全站登录态整体暴露给单个子任务。

### 10.2 立项前待拍板决策清单（Open Decisions）

| 决策项 | 备选方案 | 推荐倾向 | 拍板截止点 |
| --- | --- | --- | --- |
| **L0 不可变底座发行版** | Fedora `bootc` / Arch + OSTree / Alpine 自定义 | **Fedora `bootc`**（OCI 容器化镜像生态最成熟、A/B 回滚现成） | 第 1 周 Day 1 |
| **L3 合成器实现路线** | `Smithay` 最小模板自研 / 基于轻量 `wlroots` 合成器裁剪 | **先用 2 天原型验证 `Smithay` 模板在 QEMU+真机下的 DRM/IME 表现**，若坑多立刻切 `wlroots` 裁剪路线 | 第 4 周末（进入 Phase 3 前） |
| **开源协议选择** | MIT / Apache-2.0（内核与驱动部分遵循 GPLv2） | **自研组件（`ai-fused`、`ai-compositor`、插件）统一 Apache-2.0 或 MIT**，降低商业与社区二开门槛 | 第 1 周内 |
| **首批真机测试白名单** | 从团队现有吃灰老机中选 2–3 台 | **1 台 4GB/8GB Intel 8–10 代老笔记本 + 1 台千元 Intel N100/AMD 迷你主机** | 第 2 周末 |
| **单任务与单日 Token 熔断线** | 软提醒 / 强制暂停需审批 | **单任务默认上限 30 步、单日 API 费用超阈值自动挂起并推 IM 确认**，防止死循环烧穿额度 | 第 2 周末 |

### 10.3 Day 1 启动清单（第一周落地步骤）
* **Day 1（建仓与锁契约）**：初始化 `ai-host-os` Monorepo 目录骨架；把 `/ai/*` 目录树与 JSON 读写契约固化为可校验的 JSON Schema；锁定当前可用的 `dsh` 具体版本号。
* **Day 2–3（跑通最小镜像与 QEMU-CI）**：编写第一版 `os-image/Containerfile`（精简内核 + `systemd` + `zram` + `cgroups v2` slice 配置）与 `tools/qemu-ci/` 脚本，跑通"自动构建镜像 → 4GB QEMU 启动 → 自动抓取 `systemd-analyze` 与 `free -m` 指标"。
* **Day 4–5（打通 AI 自验证闭环）**：实现 `ai-fused` 最小只读骨架（`/ai/system/info`）并挂载 `dsh-daemon` 最小连通测试；让 Coding Agent 自主完成一次"修改代码 → 触发 QEMU-CI → 读日志定位错误 → 修复通过"的完整自闭环，随后正式开启 Phase 1–2 并行开发。
```

