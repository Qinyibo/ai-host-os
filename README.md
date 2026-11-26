# 极简 AI 主机 OS（AI-Native Minimal OS）

把 4–8GB 内存的闲置旧笔记本 / 千元迷你主机，改造成 24 小时在线、可并行执行多个 AI 任务的个人 AI 工作站。
**它不是又一个 Linux 发行版，而是一台「AI 能自己动手、人能随时接管」的机器**：桌面是真的（壁纸 + 图标 + 浮动窗口），
AI 的入口是一条常驻的胶囊，任务跑在受控的浏览器空间里，人一键接管、一键交还。

- **规格书**：[`RFC-v1.1.md`](RFC-v1.1.md)（五层架构 L0–L4、KPI、12 周 Phase 1–5、DoD、风险矩阵）
- **当前状态**：Phase 2 —— 真桌面 + 六幕演示全绿（`bash tools/qemu-ci/demo-flow.sh` 一条命令，退出码 0）
- **许可证**：Apache-2.0（L0 内核与驱动沿用上游 GPLv2）；第三方组件见 [`docs/THIRD-PARTY.md`](docs/THIRD-PARTY.md)

## 三行跑起来

```bash
# ① 前置：Linux（WSL2 需 nestedVirtualization=true）/ KVM 可读写 / 空闲内存 ≥6GB / 磁盘 ≥10GB / 端口 2224 空闲
bash tools/qemu-ci/install-deps.sh && bash tools/qemu-ci/build-image.sh demo   # 只需一次，约 12 分钟
# ② 跑：一条命令，起 VM → 热注入 → 六幕全流程 → 断言 → 截图 + JSON（约 4 分钟）
cd /mnt/d/AI-Host-OS && bash tools/qemu-ci/demo-flow.sh
# ③ 看：六幕截图 + demo-flow.json 在 /mnt/d/AI-Host-OS/out/demo-<时间戳>/，最该看的是 02-panel.png（面板展开）和 06-done.png（结果落地）
```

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
| 远程接入 / MCP：`/api/v1/*` + `POST /mcp`（8 个工具）、长期 token 多客户端可撤销 | 无 token `http=401`；`tools/list` 返回 8 个工具；`screenshot` 返回 1280×800 PNG | `docs/evidence/remote/` |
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

## 六幕演示（截图）

| 01 桌面 | 02 面板展开 |
| --- | --- |
| ![桌面](docs/evidence/demo-flow/01-desktop.png) | ![面板](docs/evidence/demo-flow/02-panel.png) |

| 04 人接管 |
| --- |
| ![接管](docs/evidence/demo-flow/04-manual-card.png) |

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
| 中文输入法（fcitx5） | 候选面板能出，但 Chromium 的 `text-input-v3` 未激活，按键直接进页面 | Q3b，见 [`docs/OPEN-QUESTIONS.md`](docs/OPEN-QUESTIONS.md) |
| QEMU 里没有绝对定位指针 | 桌面图标点击用相对指针（`qmp-click-rel.py`），真机用 libinput 正常 | 真机联调时移除 |
| 办公套件不预装 | 文档/表格/演示三个占位绑 ArtCraft Launcher（省约 400MB） | 用户按需下载 |
| SMS OTP 通道 | 无手机、adb 未进镜像，验证码场景走「人接管」 | 手机到位后 |
| 性能 | 只测功能与内存，不做 CPU 压测/延迟优化 | 16GB 机型阶段 |

## 铁律（对贡献者与 AI Agent 同样生效）

1. 先通 QEMU-CI 闭环，再写业务代码。
2. 先锁契约（`schemas/`），再写实现；任何模块不得偏离契约。
3. 每个交付必须带验收证据：命令、真实数字、日志或截图路径。
4. 只使用免费开源组件，不引入付费 API / 商业组件 / 闭源许可证工具。
5. 不在仓库内写入密钥、Token、Cookie。
6. 像素判据只用于「是不是同一帧」，不用来证明「变化够不够大」；状态变化一律由语义断言证明。
