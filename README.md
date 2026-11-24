# 极简 AI 主机 OS（AI-Native Minimal OS）

把 4–8GB 内存的闲置旧笔记本 / 千元迷你主机，改造成 24 小时在线、可并行执行多个 AI 任务的个人 AI 工作站。

- **规格书**：[`RFC-v1.1.md`](RFC-v1.1.md)（五层架构 L0–L4、KPI、12 周 Phase 1–5、DoD、风险矩阵）
- **当前状态**：Phase 1 骨架（QEMU-CI 自验证闭环 + `/ai/*` 契约 + monorepo 结构）。**尚未写业务实现**。
- **许可证**：Apache-2.0（L0 内核与驱动沿用上游 GPLv2）

## 五层架构

| 层 | 组件 | 目录 |
| --- | --- | --- |
| L4 智能体大脑 | DeepSeek Harness (`dsh`) 单守护进程 + Cordis 插件 | `services/dsh-plugins/` |
| L3 视觉与交互 | `ai-compositor`（液态鼠标 / 点阵看板 / 三段式睡眠） | `crates/ai-compositor/` |
| L2 执行与能力 | `ai-fused`（FUSE `/ai/*`）、`ai-browserd`（共享 Chromium 池） | `crates/ai-fused/`、`services/browser-pool/` |
| L1 零成本远程 | IM 出站反连网关、Tailscale | `services/dsh-plugins/plugin-im-bridge/` |
| L0 极简底座 | 不可变根分区 + zram + cgroups v2 + A/B 回滚 | `os-image/` |

层与层之间只允许通过**标准文件读写**与**本地 Socket 契约**通信，禁止跨层引用内部实现。契约见 [`schemas/`](schemas/README.md)。

## 目录

```text
ai-host-os/
├── os-image/                  # L0: 镜像构建（Containerfile / 裁剪清单 / sysctl / systemd slice）
├── crates/                    # L2 & L3 核心自研（Rust）
│   ├── ai-fused/              # FUSE 虚拟文件系统守护进程（挂载 /ai/*）
│   ├── ai-compositor/         # 极简 Wayland 合成器
│   └── ai-powerd/             # 电源 / DPMS / cgroup 冻结调度
├── services/                  # L1 & L2 业务胶水（TypeScript / Node.js）
│   ├── browser-pool/          # 共享 Chromium + CDP 多空间调度
│   ├── dsh-plugins/           # dsh 插件包（fuse-os / browser / im-bridge）
│   └── desktop-shell/         # Active 态极简桌面 UI
├── schemas/                   # /ai/* 契约（JSON Schema + 文本契约 + 校验器）
├── tools/qemu-ci/             # 自验证闭环：构建镜像 → QEMU 启动 → 抓指标/日志/截屏
├── docs/                      # 实施计划与决策记录
└── out/                       # CI 产物（不入库）
```

## 快速开始（构建环境：WSL 发行版 `ai-host-build`）

```bash
# 1. 安装依赖（Ubuntu 24.04）
bash /mnt/d/AI-Host-OS/tools/qemu-ci/install-deps.sh

# 2. 校验 /ai/* 契约
python3 /mnt/d/AI-Host-OS/schemas/validate.py --selftest

# 3. 跑一次完整 QEMU-CI（构建镜像 → 4GB QEMU 启动 → 抓指标）
bash /mnt/d/AI-Host-OS/tools/qemu-ci/ci.sh
# 结果在 /mnt/d/AI-Host-OS/out/<run-id>/
```

## 铁律（对贡献者与 AI Agent 同样生效）

1. 先通 QEMU-CI 闭环，再写业务代码。
2. 先锁契约（`schemas/`），再写实现；任何模块不得偏离契约。
3. 每个交付必须带验收证据：命令、真实数字、日志或截图路径。
4. 只使用免费开源组件，不引入付费 API / 商业组件 / 闭源许可证工具。
5. 不在仓库内写入密钥、Token、Cookie。
