# 极简 AI 主机 OS（AI-Native Minimal OS）

把 4–8GB 内存的闲置旧笔记本 / 千元迷你主机，改造成 24 小时在线、可并行执行多个 AI 任务的个人 AI 工作站。
**它不是又一个 Linux 发行版，而是一台「AI 能自己动手、人能随时接管」的机器**：桌面是真的（壁纸 + 图标 + 浮动窗口），
AI 的入口是一条常驻的胶囊，任务跑在受控的浏览器空间里，人一键接管、一键交还。

- **规格书**：[`RFC-v1.1.md`](RFC-v1.1.md)（五层架构 L0–L4、KPI、12 周 Phase 1–5、DoD、风险矩阵）
- **当前状态**：Phase 2 —— 真桌面 + 六幕演示全绿（`bash tools/qemu-ci/demo-flow.sh` 一条命令，退出码 0）
- **许可证**：Apache-2.0（L0 内核与驱动沿用上游 GPLv2）；第三方组件见 [`docs/THIRD-PARTY.md`](docs/THIRD-PARTY.md)

## 关键截图（QEMU 里真跑出来的，不是示意图）

| 桌面（壁纸 + 4 个真图标 + 右下角 AI 胶囊） | 中文输入（打 `hao` 出候选条，按 1 上屏） |
| --- | --- |
| ![桌面](docs/evidence/demo-flow/01-desktop.png) | ![中文候选](docs/evidence/demo-flow/02c-ime-candidates.png) |

| 人接管（AI 停在需要确认的页面） | 完成（结果文件落盘，正文可读） |
| --- | --- |
| ![接管卡](docs/evidence/demo-flow/04-manual-card.png) | ![完成](docs/evidence/demo-flow/06-done.png) |

## 三行跑起来

```bash
# ① 前置（一次）：装依赖 + 构建 demo 镜像（要联网；首次含 apt 下载，缓存命中后重建约 3 分钟）
bash tools/qemu-ci/install-deps.sh && bash tools/qemu-ci/build-image.sh demo
# ② 跑（一条命令、无人交互）：起 VM → 六幕全流程 → 语义断言 → 截图 + JSON
#    想自己盯着屏幕看：双击仓库根目录的 `运行系统.cmd`（走同一条 run-local.sh 路径，开 QEMU 窗口）
cd /mnt/d/AI-Host-OS && bash tools/qemu-ci/demo-flow.sh
# ③ 看：六幕截图 + demo-flow.json 在 out/demo-<时间戳>/；最该看 02-panel.png（面板展开）和 06-done.png（结果落地）
```

**实测耗时（2026-11-27 干净状态：无 VM、无残留锁、端口 2224 空闲）**：
`demo-flow.sh` **332 秒（5 分 32 秒）**，exit code **0**；其中六幕本身 **3 分 49 秒**；
跑完自动清 VM，2224 释放。镜像与仓库内容一致时脚本会**自动跳过热注入**（证据拍的就是 `.img` 本身）。

**双击 `运行系统.cmd` 实测**：开机进真桌面（壁纸 + 左侧 4 图标 + AI 胶囊），点胶囊展开面板、打 `hao` 出候选条、
文件管理器进 `/work` 有说明文件——四张现场截图在 [`docs/evidence/local-demo/`](docs/evidence/local-demo/)。

## 硬件要求

| 档位 | 内存 | 说明 |
| --- | --- | --- |
| **最低** | **4GB** | 桌面 + 面板 + AI 胶囊常驻约 600MB；浏览器池再开就会紧。这台机器上验证的就是 4GB 口径 |
| **推荐** | **8GB** | 能同时挂 2–3 个重站点（在线文档 / 设计工具）而不触发回收 |
| 磁盘 | ≥8GB（镜像表观 8.0GB / 实占 3.5GB） | 根分区装完基础应用后剩约 3.7GB，办公套件按需下载 |
| CPU | x86_64，支持 KVM 虚拟化 | 无 KVM 会退化为软件模拟，界面卡到不可用 |
| 显示 | 1280×800 及以上的 DRM/KMS 设备 | QEMU 里是 virtio-gpu；真机用普通显卡即可 |

### 版本要求

| 项 | 要求 | 说明 |
| --- | --- | --- |
| 系统 | Ubuntu 24.04（noble）或 WSL2 上的同版本发行版 | 本机 WSL 发行版名 **`ai-host-build`**（`wsl -d ai-host-build`），仓库在 `/mnt/d/AI-Host-OS` |
| WSL2 | `.wslconfig` 里 `nestedVirtualization=true` | 否则 `/dev/kvm` 不存在，脚本第一项前置就报错退出 |
| KVM | `/dev/kvm` 可读写 | 无 KVM 会退化为 TCG，六幕会慢到不可用（脚本会明确报「KVM 不可用」） |
| 内存 / 磁盘 | 宿主空闲 ≥6GB，磁盘 ≥10GB | VM 用 `-m 4096`；镜像表观 8GB / 实占 3.5GB |
| 命令 | `qemu-system-x86_64`、`qemu-img`、`/usr/share/OVMF/OVMF_{CODE,VARS}_4M.fd`、`python3`+`Pillow`、`ssh`/`scp` | `install-deps.sh` 会一次装齐 |
| 端口 | 2224 空闲（外部 MCP 验收另需 8088） | 脚本自己检查，占用会明确报是谁占的 |

### 失败怎么办

| 现象 | 原因 / 处理 |
| --- | --- |
| 第一行就退，打印 `缺少命令: xxx` | 先跑 `bash tools/qemu-ci/install-deps.sh` |
| `KVM 不可用` | WSL2 开 `nestedVirtualization=true` 后 `wsl --shutdown`；或确认 `/dev/kvm` 权限 |
| `FATAL: another session holds demo.lock` | 有上一轮还在跑：`pgrep -f demo-flow.sh` 看 PID，别并发跑（两轮会互相覆盖截图） |
| `端口 2224 被占用` | 脚本只清「自己 state 目录」的残留 VM，别人的 VM 一律不碰——按提示换 `DEMO_SSH_PORT=2225` 或手工收尾 |
| 断言 FAIL | 当轮产物留在 `out/demo-<时间戳>/`（不会被下一轮覆盖），先看该目录 `demo-flow.json` 里 `fails` 字段 |
| 想看更细的日志 | 全程日志在 `/srv/ai-host-os/logs/demo-*.log`；VM 串口日志在 `/srv/ai-host-os/run/demo/serial.log` |

脚本**自己检查前置**（KVM、依赖命令、Pillow、OVMF、ssh 私钥、demo 镜像、宿主内存、磁盘），缺什么就报哪一条并退出，
不让人猜；同一时刻只允许一个实例（flock），失败的一轮留在 `out/`，绝不覆盖已提交的证据。

## 现在能做什么（都有实测证据）

| 能力 | 实测 | 证据 |
| --- | --- | --- |
| 真桌面：壁纸 + 桌面图标（`ai-desktop`，layer-shell background 层） | **装了 4 个就画 4 个**（文件 / ArtCraft / 终端 / 设置，单列竖排、全是真图标）；主色占比 6.1%；关掉它整屏差 1,023,999px | `docs/evidence/desktop/`、`docs/evidence/demo-flow/01-desktop.png` |
| 应用窗口默认浮动（960×640 + 级联错位），平铺保留在 `Super+t` | 三应用同开时壁纸占比 54.9%（硬线 >15%） | `docs/evidence/desktop/02-three-apps.png` |
| AI 胶囊 / 面板：收起 420×64、展开 900×620，全部是**真窗口**（sway IPC 改几何） | `rect=420×64 @848,728`、`900×620 @190,90`，`floating=true` | `out/demo-*/0{1,2}-panel-*.json` |
| AI 做事 + 人接管：任务卡 8 种状态、`等你确认`/`你在操作`/`交还 AI 继续` | 六幕 03–06 语义断言全过（CDP 读真实 DOM） | `docs/evidence/demo-flow/` |
| 结果**随时可见**：任务还在 running 时结果文件就已经显示在「项目资料」 | `result.txt · 41 字节` + 正文 | `docs/evidence/demo-flow/05-handback-running.png` |
| 远程接入 / MCP：`/api/v1/*` + `POST /mcp`（8 个工具）、长期 token 多客户端可撤销 | 无 token `http=401`；`tools/list` 返回 8 个工具；**外部客户端（Windows 侧独立 curl）实测** `exec`/`logs`/`screenshot` 全通，截屏 1280×800 | `docs/evidence/remote/`、[`docs/specs/REMOTE.md`](docs/specs/REMOTE.md) |
| 基础应用（全部真跑过）：PCManFM / mpv / imv / ArtCraft Launcher / Foot / Xarchiver | 12 条 `.desktop`，pcmanfm 真列 `/` 26 项、mpv 真放 H.264 | `docs/evidence/apps/` |
| 软件 Vulkan（lavapipe）+ nftables 默认 drop | `deviceName = llvmpipe (LLVM 17.0.6)`；`policy drop`，`https443=200`、`tcp25=BLOCKED` | `docs/evidence/apps/vulkan-icd.txt`、`docs/evidence/apps/nft-ruleset.txt` |

## 实测数字（4GB 机型口径）

| 项 | 数字 | 样本 |
| --- | --- | --- |
| 空闲内存 | `used 592MB` / 3910MB（含 Chromium 池 + 桌面 + ai-desktop） | demo 镜像，QEMU `-m 4096` |
| 四应用同开峰值 | `used 693MB` | pcmanfm + mpv + ArtCraft + imv |
| 冷启动 | `2.227s`（kernel 1.364s + userspace 862ms） | `systemd-analyze` |
| 镜像体积 | 表观 8.0GB，实占约 3.4GB | `du --apparent-size` / `du` |
| 根盘（装完基础应用） | `7.3G 总 / 3.7G 空闲` | guest `df -h /` |
| 桌面进程 | `ai-desktop` RSS 17.9MB | `ps -o rss` |

## 六幕演示（其余截图）

| 02 面板展开 | 05 交还后 AI 继续跑 |
| --- | --- |
| ![面板](docs/evidence/demo-flow/02-panel.png) | ![交还](docs/evidence/demo-flow/05-handback-running.png) |

## 五层架构

| 层 | 组件 | 目录 |
| --- | --- | --- |
| L4 智能体大脑 | DeepSeek Harness (`dsh`) 单守护进程 + Cordis 插件 | `services/dsh-plugins/` |
| L3 视觉与交互 | `ai-desktop`（真桌面背景层）、`ai-compositor`（液态鼠标 / 点阵看板） | `crates/ai-desktop/`、`crates/ai-compositor/` |
| L2 执行与能力 | `ai-fused`（FUSE `/ai/*` + 桌面前端 + REST/MCP）、`ai-browserd`（共享 Chromium 池） | `crates/ai-fused/`、`services/browser-pool/` |
| L1 零成本远程 | `/api/v1/*` + MCP Streamable HTTP（`/mcp`）、IM 出站反连网关 | `os-image/lib/ai-remote.py` |
| L0 极简底座 | 不可变根分区 + zram + cgroups v2 + A/B 回滚 + nftables 默认 drop | `os-image/` |

层与层之间只允许通过**标准文件读写**与**本地 Socket 契约**通信，禁止跨层引用内部实现。契约见 [`schemas/`](schemas/README.md)。

## 目录

```text
ai-host-os/
├── os-image/                  # L0: 镜像构建（rootfs 裁剪 / sysctl / systemd units / 桌面与会话脚本）
├── crates/                    # L2 & L3 核心自研（Rust）
│   ├── ai-fused/              # FUSE 虚拟文件系统 + 桌面 HTTP 前端 + REST/MCP
│   ├── ai-desktop/            # 真桌面背景层（壁纸 + 图标，wlr-layer-shell）
│   ├── ai-compositor/         # 极简 Wayland 合成器（液态鼠标 / 点阵看板）
│   └── ai-powerd/             # 电源 / DPMS / cgroup 冻结调度
├── services/                  # L1 & L2 业务胶水（TypeScript / Node.js）
│   ├── browser-pool/          # 共享 Chromium + CDP 多空间调度
│   ├── dsh-plugins/           # dsh 插件包（fuse-os / browser / im-bridge）
│   └── desktop-shell/         # 桌面 UI 静态资源
├── schemas/                   # /ai/* 契约（JSON Schema + 文本契约 + 校验器）
├── tools/qemu-ci/             # 自验证闭环：构建镜像 → QEMU 启动 → 六幕断言 → 截图/JSON
├── docs/                      # 实施计划、决策记录、证据
└── out/                       # CI 产物（不入库）
```

## 已知限制（诚实清单）

| 限制 | 现状 | 计划 |
| --- | --- | --- |
| **中文输入依赖 fcitx5** | 系统级链路已打通（实测在 Chromium 里打出「你好」，见 [`docs/evidence/ime-zh.png`](docs/evidence/ime-zh.png)）；但它是 fcitx5 + `--enable-wayland-ime` + 上下文切到 `pinyin` 三步缺一不可，镜像里必须带着 fcitx5 | 真机阶段做首次启动自检，缺任何一环在桌面直接提示 |
| **IME 在部分场景走 X11 路线** | 原生 Wayland 应用走 `zwp_text_input_v3`；Xwayland 里的老程序走 XIM，候选框位置不总跟随、焦点偶发丢失 | 用原生 Wayland 版应用替换；或给 Xwayland 指定 fcitx 的 XIM 名称 |
| **系统候选面板在 sway 下不上屏（Q3c）** | fcitx5 确实在画候选（WAYLAND_DEBUG 有 damage），但 sway 1.9/wlroots 不把 `zwp_input_popup_surface_v2` 映射上屏；原生 Wayland 的 foot 一样看不到 | 已在自家搜索框/AI 框做页面内候选条（现用方案）；换合成器是后续选项，见 [`docs/OPEN-QUESTIONS.md`](docs/OPEN-QUESTIONS.md) |
| **浏览器空间常驻数量受内存限制** | 4GB 机实测：空载 `used 592MB`，四应用同开 693MB；Chromium 每个重站点 150–250MB | **4GB → 同时 2–3 个重站点**（在线文档/设计工具），8GB 可放宽到 5–6 个；超了走「冻结/回收」 |
| 办公套件不预装 | 文档/表格/演示三个占位绑 ArtCraft Launcher（省约 400MB） | 用户按需下载 |
| 搜索结果 / 任务槽位 | 目前是单机单用户模型，没有多用户与权限隔离 | Phase 3 |
| SMS OTP 通道 | 无手机、adb 未进镜像，验证码场景走「人接管」 | 手机到位后 |
| 性能 | 只测功能与内存，不做 CPU 压测 / 延迟优化 | 16GB 机型阶段 |

## 铁律（对贡献者与 AI Agent 同样生效）

1. 先通 QEMU-CI 闭环，再写业务代码。
2. 先锁契约（`schemas/`），再写实现；任何模块不得偏离契约。
3. 每个交付必须带验收证据：命令、真实数字、日志或截图路径。
4. 只使用免费开源组件，不引入付费 API / 商业组件 / 闭源许可证工具。
5. 不在仓库内写入密钥、Token、Cookie。
6. 像素判据只用于「是不是同一帧」，不用来证明「变化够不够大」；状态变化一律由语义断言证明。
