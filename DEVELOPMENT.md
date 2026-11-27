# 开发指南（DEVELOPMENT）

> 目标：一个没碰过这个项目的人，能在半小时内跑起来、改一行、看到效果。
> 环境相关的准确版本记录在 [`docs/BUILD-ENV.md`](docs/BUILD-ENV.md)，这里只讲怎么做。

## 0. 环境

| 项 | 值 |
| --- | --- |
| 发行版 | Ubuntu 24.04（noble），WSL2 里发行版名 **`ai-host-build`**（`wsl -d ai-host-build`） |
| 仓库路径 | Windows `D:\AI-Host-OS` ⇄ WSL `/mnt/d/AI-Host-OS` |
| 大产物 | `/srv/ai-host-os/`（镜像 `images/`、缓存 `cache/`、日志 `logs/`、VM 状态 `run/`） |
| 依赖 | `bash tools/qemu-ci/install-deps.sh` 一次装齐（qemu、OVMF、python3+Pillow、ssh/scp） |
| 硬要求 | `/dev/kvm` 可读写（WSL2 需 `nestedVirtualization=true`）、宿主空闲内存 ≥6GB、磁盘 ≥10GB |

所有命令都在 WSL 里跑：`wsl -d ai-host-build -- bash -lc '<命令>'` 或直接进发行版。

## 1. 两种构建路径：`build-image.sh` 与 `hot.sh`

| | `build-image.sh` | `hot.sh` |
| --- | --- | --- |
| 产出 | 磁盘镜像 `.img`（可 UEFI 启动） | 往**常驻 VM** 里 rsync 改动 |
| 耗时 | 缓存命中 **约 3 分钟**；`PROVISION_VER` 变更要重装内核/包，**6–9 分钟** | **11 秒/轮**（实测，提交 `67e6c57`） |
| 什么时候用 | 改了内核/包/镜像组装/首次构建；**发布前** | 改脚本/服务/UI，想快速看效果 |
| 镜像 | `images/ai-host-os-demo.img`（demo）、`ai-host-os-ci.img`（无头 CI）、`ai-host-os-hot.img`（热注入） | 只走 `ai-host-os-hot.img` |
| 命令 | `bash tools/qemu-ci/build-image.sh --demo` | `bash tools/qemu-ci/hot.sh`（`--stop` 停 VM） |

**缓存机制**：`build-image.sh` 有两级缓存——`minbase`（联网一次）与 `provisioned-v<PROVISION_VER>`
（内核 + 包集合）。改了 `os-image/` 内容只会重建后半段；只有动内核/包才需要 `PROVISION_VER=15 ...` 加一。

## 2. 三种验证节奏

| 层级 | 命令 | 耗时 | 什么时候跑 |
| --- | --- | --- | --- |
| **L0 契约/纯逻辑** | `python3 schemas/validate.py --selftest` | 秒级 | 每次改契约/数据格式 |
| **L1 热注入冒烟** | `bash tools/qemu-ci/hot.sh` | ≤90 秒 | 改服务/脚本，要真环境冒烟 |
| **L2 端到端** | `bash tools/qemu-ci/demo-flow.sh` | **332 秒**（六幕 + 断言 + 截图） | 提交前、镜像相关改动、发版 |

`ci.sh` 是分阶段的（`bash tools/qemu-ci/ci.sh --stage <名字>`），可以单跑一个阶段；
**L2 全量**包含 7 次冷启采样 + 六幕，项目文档里没有记过总时长，日常请用 `demo-flow.sh` 作为端到端口径。

## 3. 改一行 UI：不进镜像也能看（与 `hot.sh` 同量级）

VM 常驻（`hot.sh` 或 `run-local.sh`）时，UI 是 **ai-fused 从磁盘直接读** `/usr/share/ai-host/ui/`，
所以改了 `os-image/ui/*` 只需要「拷进去 + 让页面重载 + 截图」：

```bash
# 1) 拷 UI（demo VM 用 2224，hot VM 用 2222）
scp -r -P 2224 os-image/ui/. root@127.0.0.1:/usr/share/ai-host/ui/

# 2) 让 kiosk 页面重载（≈1s；token 在 sessionStorage 里，重载不丢）
ssh -p 2224 root@127.0.0.1 'printf "location.reload()" > /tmp/r.js && /opt/node/bin/node /tmp/cdp-eval.mjs 9333 /tmp/r.js'

# 3) 截图看效果（guest 内 grim，抓的是合成器输出，不是 QEMU 的 framebuffer）
ssh -p 2224 root@127.0.0.1 'bash /usr/local/bin/ai-shot.sh' && scp -P 2224 root@127.0.0.1:/tmp/shot.png .
```

这条链路和 `hot.sh` 一样是「传输 + 重载 + 截图」，**比重建镜像（3–6 分钟）快一个数量级**。
`cdp-eval.mjs` 在 `tools/qemu-ci/`，用前先拷到 guest `/tmp/`（`hot.sh` 会自动拷）。

> 注意：改了 `ai-shell-kiosk.sh`（sway 配置）需要 `systemctl restart ai-shell-kiosk`；
> 改了 Rust（`ai-fused` / `ai-desktop`）必须先 `cargo build --release`，再把二进制拷进去重启对应服务。

## 4. Rust 二进制

```bash
cd crates && CARGO_TARGET_DIR=/srv/ai-host-os/artifacts/rust-target cargo build --release -p ai-fused
# 产物：/srv/ai-host-os/artifacts/rust-target/release/{ai-fused,ai-desktop}
```

`build-image.sh` 会把这个目录里的两个二进制打进镜像；`hot.sh` 会直接拷进运行中的 VM。

## 5. 跑一次「用户能看到」的 demo

```bash
# 有窗口（Windows 下双击 运行系统.cmd 等价于这条）
bash tools/qemu-ci/run-local.sh --gtk
# 无窗口 + VNC
bash tools/qemu-ci/run-local.sh --vnc
# 什么都不弹（只写串口日志）
bash tools/qemu-ci/run-local.sh
```

**退出**：guest 里 `poweroff`，或直接关窗口。VM 的 QMP 在 `/srv/ai-host-os/run/local-demo/qmp.sock`。

## 6. 常见失败

| 现象 | 原因 / 处理 |
| --- | --- |
| `缺少命令: xxx` | 先跑 `install-deps.sh` |
| `KVM 不可用` | WSL2 里 `.wslconfig` 开 `nestedVirtualization=true`，然后 `wsl --shutdown` 重进 |
| `another session holds demo.lock` | 有上一轮在跑：`pgrep -f demo-flow.sh` 看进程；**不要并发**（两轮会互相覆盖证据） |
| `端口 2224 被占用` | 脚本只清自己 state 目录的残留 VM；换 `DEMO_SSH_PORT=2225` 或手工收尾 |
| 断言 FAIL | 当轮产物在 `out/demo-<时间戳>/`（不会被下一轮覆盖），先看 `demo-flow.json` 的 `fails` |
| 双击 `运行系统.cmd` 只看到文字控制台 | 已经修过（`23686a7`）：必须用 `-vga none -device virtio-gpu-pci`，**不要改回 `virtio-vga`**——那会让 DRM 变 `card1`，kiosk 单元的 `ConditionPathExists=/dev/dri/card0` 直接跳过整个桌面 |
| `build-image.sh demo` 建出来的是无头 CI 镜像 | 以前是静默忽略位置参数；现在 `demo` / `--demo` 都认，**不认识的参数直接报错退出**（不会再悄悄建成 CI 镜像） |
| 双击 `运行系统.cmd` 后弹窗/中文乱码 | `.cmd` 里不要写中文（cmd 代码页会把它切坏，UTF-8/GBK 都踩过）。该文件保持纯 ASCII，中文提示由 `tools/qemu-ci/launcher-check.sh` 用 UTF-8 打印（`.cmd` 已 `chcp 65001`） |
| 页面显示「读取失败: HTTP 401」 | 首屏 token 没注入成功；检查 `/run/ai-host/ui.token` 与 `ai-fused` 是否在跑（占位符必须是 `__AI_TOKEN_VALUE__`） |
| 面板/文字发白 | 查 `.capsule[hidden]` 是否 `display:none !important`（历史坑，见 `ARCHITECTURE.md`） |
| VM 起来但桌面没反应 | guest 里 `systemctl status ai-shell-kiosk`；`/dev/dri` 只有 `card1` 就是上面那条 GPU 参数问题 |

## 7. 提交前自检

```bash
python3 schemas/validate.py --selftest      # 契约 42 项
bash tools/qemu-ci/demo-flow.sh             # 六幕 + 断言（332 秒）
python3 tools/ci/check-links.py             # 文档相对链接 0 断链
git status --short                           # 树要干净
```

约定：一个里程碑只开一件、做完提交；证据放 `docs/evidence/` 并在 `docs/evidence/README.md` 登记。

## 8. 隔离要求（本机特有）

这台机器上还有一个 `Ubuntu-24.04` 发行版（里面有 231GB 编译工作区）。
**所有操作只在 `ai-host-build` 里做**，不要 `--unregister/--terminate/--mount`，不要动 `D:\WSL\` 的镜像文件。
大产物一律落 `/srv/ai-host-os/`。
