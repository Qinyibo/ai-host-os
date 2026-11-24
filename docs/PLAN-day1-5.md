# Day 1–5 实施计划（Phase 1 骨架与闭环）

> 来源：`RFC-v1.1.md` §9.1、§9.2（Phase 1 DoD）、§10.3（Day 1 启动清单）、§2.2（monorepo 结构）、§4.1（`/ai/*` 契约）。
> 原则：**先通自验证闭环，再铺业务代码**；每一行代码都要能用一条命令证明它对。

## 0. 环境事实（已核实）

| 项 | 值 |
| --- | --- |
| 构建主机 | Windows 11 + WSL2，内核 `6.18.58.1-microsoft-standard-WSL2` |
| 专用发行版 | `ai-host-build`（Ubuntu 24.04，root，955G 空闲，与 `Ubuntu-24.04` 的 `/root` 完全隔离） |
| 仓库 | `/mnt/d/AI-Host-OS`（Windows `D:\AI-Host-OS`），**唯一**允许写的仓库位置 |
| 大产物 | `/srv/ai-host-os/`（镜像、rootfs 缓存、QEMU 运行态） |
| 结果回传 | `仓库/out/<run-id>/` |
| 虚拟化 | `/dev/kvm` 可用，QEMU 用 `-accel kvm`（无 KVM 时自动降级 TCG） |
| 容器 | podman 4.9.3 + overlayfs（**docker.io 不可达**，registry 拉取走不通） |
| 固件 | OVMF 4M（`/usr/share/OVMF/OVMF_CODE_4M.fd`） |

> 硬性禁止（对 AI Agent 同样生效）：不碰 `Ubuntu-24.04` 的 `/root`、不碰 `D:\WSL\`、不改宿主机网络/分区/引导、
> 不 `git clean` / `git reset --hard` / `rm -rf` 用户数据、不覆盖非本轮创建的文件。

## 1. Day 1 — 建仓与锁契约（已完成）

| 步骤 | 产物 | 验收命令 | 通过标准 |
| --- | --- | --- | --- |
| 1.1 monorepo 骨架 | `os-image/`、`crates/{ai-fused,ai-compositor,ai-powerd}`、`services/{browser-pool,dsh-plugins,desktop-shell}`、`tools/qemu-ci/` | `ls -1 /mnt/d/AI-Host-OS` | 目录与 RFC §2.2 一一对应，无自创结构 |
| 1.2 治理文件 | `README.md`、`LICENSE`(Apache-2.0)、`.gitignore` | `head -3 LICENSE` | 许可证与 §10.2 推荐一致 |
| 1.3 `/ai/*` 契约 | `schemas/contracts.json` + 22 个 schema + 文本契约 | `python3 schemas/validate.py --selftest` | **24/24 通过**，且含 RFC §4.2 两个样例原文 |
| 1.4 首个 commit | git 历史 | `git -C /mnt/d/AI-Host-OS log --oneline` | 单次 commit 包含上述全部产物 |

契约是**冻结层**：L2/L3/L4 任何模块只能按 `schemas/contracts.json` 的路径、方向（ro/rw/wo/append）、
审批级别（L0/L1/L2）读写，禁止绕过。

## 2. Day 2–3 — 最小镜像 + QEMU-CI 闭环

| 步骤 | 产物 | 验收命令 | 通过标准 |
| --- | --- | --- | --- |
| 2.1 依赖安装 | `tools/qemu-ci/install-deps.sh`、`env-report.sh` | `bash tools/qemu-ci/env-report.sh` | qemu/podman/debootstrap/OVMF 版本齐全，KVM 可用 |
| 2.2 镜像构建 | `os-image/Containerfile`、`tools/qemu-ci/build-image.sh` | `bash tools/qemu-ci/build-image.sh` | 产出 `ai-host-os-ci.img`（GPT：ESP+root），OCI 镜像 < 400MB |
| 2.3 引导 | systemd-boot + OVMF，`vda2` 为 root | `qemu.cmd.txt` | UEFI 固件 → systemd-boot → kernel → systemd 全部走通 |
| 2.4 采集探针 | `tools/qemu-ci/guest/{collect.sh,ai-ci-collect.{service,timer}}` | `bash tools/qemu-ci/run-qemu.sh out/<id>` | 串口出现 `===AI_CI_READY===`，guest 自动关机 |
| 2.5 指标抓取 | `systemd-analyze`、`free -m`、journald err、cgroup 限额 | `python3 tools/qemu-ci/parse-report.py out/<id>` | 生成 `metrics.json` + `summary.md`，数字非空 |
| 2.6 截屏 | `qmp-screendump.py` + `ppm2png.py` | `ls out/<id>/screen.png` | PNG 可打开，画面为 guest 控制台 |

**闭环定义（本阶段）**：一条命令 `bash tools/qemu-ci/ci.sh` 完成
「契约校验 → 构建镜像 → 4GB QEMU 启动 → 抓 4 类证据 → 出报告」，失败时能在 `out/<id>/` 里定位原因。

本阶段**不做**：ai-fused 实现、浏览器池、合成器——先让机器能自己证明自己。

## 3. Day 4–5 — ai-fused 最小只读骨架 + dsh 连通 + 自闭环演练

| 步骤 | 产物 | 验收命令 | 通过标准 |
| --- | --- | --- | --- |
| 3.1 `ai-fused` 最小骨架 | `crates/ai-fused/`（Rust + fuser），只实现 `/ai/system/info` + `/ai/tasks/summary` 只读 | `cargo test -p ai-fused` + QEMU 内 `cat /ai/system/info` | 输出通过 `schemas/system/info.schema.json` 校验 |
| 3.2 systemd 集成 | `ai-fused.service`（`Type=notify`, `Restart=on-failure`） | `systemctl status ai-fused` | 挂载点 `/ai` 存在，`mount | grep fuse` 有记录 |
| 3.3 `dsh` 单守护进程 | `services/dsh-plugins/plugin-fuse-os`，锁定 dsh 版本号 | `dsh --version` + 插件读 `/ai/system/info` | dsh 通过文件读取拿到系统状态（无私有协议） |
| 3.4 自闭环演练 | `docs/SELFTEST.md` 记录一次「改代码 → CI → 读日志 → 修」全过程 | `bash tools/qemu-ci/ci.sh` 两轮对比 | 第二轮指标改善或问题被定位并记录 |

Phase 1 DoD（RFC §9.2）对照：QEMU 4GB ≤5s 开机、无头空载 ≤280MB、`dsh` 能读写 `/ai/system/info`。
本仓库 `out/<run-id>/summary.md` 的 KPI 表就是这三条的验收证据。

**当前实测（run `20261124T223440`，详见 `docs/RUN-REPORT.md`）**：
开机 2.070s（kernel 1.311s + userspace 759ms）、空载内存 269MB、zram swap 3909MB、
journald 错误 0 行、三棵 cgroup slice 限额全部生效。前两条 Phase 1 KPI 已在 QEMU 内达标，
待补的是 `ai-fused` + `dsh` 连通（3.1–3.4）。

## 4. 待拍板（RFC §10.2，需要用户决定，下列不自行改方向）

| # | 决策 | 现状/阻塞 | 建议 |
| --- | --- | --- | --- |
| D1 | L0 底座发行版 | registry 不可达，当前用 Ubuntu 24.04 + debootstrap 产 rootfs，Containerfile 从 `scratch` 起 | 先用可离线构建的 Ubuntu 跑通闭环；等能访问 quay.io 再切 `fedora-bootc`（Containerfile 上层不变） |
| D2 | 合成器路线 | 未开始（Phase 3） | 按 RFC：先 2 天 Smithay 最小模板，坑多切 wlroots 裁剪 |
| D3 | 开源协议 | 已放 Apache-2.0 草案 | 确认 Apache-2.0（含专利授权），内核/驱动沿用 GPLv2 |
| D4 | 首批真机白名单 | 未定 | 1 台 4–8GB Intel 8–10 代笔记本 + 1 台 N100/Ryzen 迷你主机 |
| D5 | Token 熔断线 | 未定 | 单任务 30 步、单日费用阈值自动挂起 + IM 确认 |

## 5. 本轮已知偏差（需记录在案）

1. **镜像来源**：docker.io / quay.io 不可达（registry 超时），改用 `debootstrap` + `podman build FROM scratch`；
   产物仍是标准 OCI 镜像，切换到 bootc 时只替换 Containerfile 的 `FROM`。
2. **KPI 口径**：`systemd-analyze` 数字来自 QEMU/KVM + virtio，不是真机 SSD；Phase 4 才做真机烤机。
3. **截屏内容**：合成器尚未实现（Phase 3），当前截的是 guest 控制台横幅，仅证明截屏链路可用。

## 6. 每次交付的固定证据清单

```text
out/<run-id>/
├── contracts.txt     # /ai/* 契约校验（24/24）
├── build.txt         # 镜像构建日志（podman build 全量）
├── qemu.cmd.txt      # 真实 QEMU 命令行
├── serial.log        # 完整串口日志（含 AI_CI_REPORT 段）
├── screen.png        # 截屏
├── metrics.json      # 结构化指标
└── summary.md        # 开机耗时 / 内存 / KPI 对照
```

验收命令：`bash tools/qemu-ci/ci.sh`，然后看 `out/<run-id>/summary.md` 与 `metrics.json`。
