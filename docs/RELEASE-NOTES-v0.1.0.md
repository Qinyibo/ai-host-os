# v0.1.0 —— 第一台「能开机、能干活、人能随时接管」的 AI 主机

> 这不是发行版发布，是第一版**可运行、可验收**的里程碑：QEMU 里一条命令跑完六幕，
> 双击 `运行系统.cmd` 就能进真桌面。所有数字都有截图/日志，路径写在下面。

## 这一版做了什么

- **真桌面**：壁纸 + 左侧 4 个真图标（文件 / ArtCraft / 终端 / 设置）+ 右下角 AI 胶囊；
  应用窗口默认浮动、级联错位，壁纸始终露出来（`ai-desktop` 跑在 wlr-layer-shell 背景层）。
- **AI 胶囊 / 面板**：收起 420×64、展开 900×620，都是**真窗口**（sway IPC 改几何），不是网页模拟。
- **一件事的完整闭环**：提任务 → AI 在受控浏览器里跑 → 停在需要人确认的页面 → **人一键接管** → **交还 AI 继续** → 结果落盘可见；六幕每一幕都有 CDP 语义断言，不靠像素判成功。
- **系统级中文**：Chromium 里真打出「你好」（fcitx5 + `--enable-wayland-ime` + 上下文切 pinyin 三步），
  自家搜索框/AI 框另有页面内候选条兜底。
- **远程接入**：`/api/v1/*` + MCP（8 个工具），由 Windows 侧独立客户端实测 `exec`/`logs`/`screenshot` 通过。
- **可复现交付**：`demo-flow.sh` 一条命令 332 秒跑完六幕（exit 0）；镜像与仓库内容一致时**自动跳过热注入**，证据拍的就是 `.img` 本身；`image-parity.sh` 逐文件比对镜像与仓库。

## 三条命令怎么跑

```bash
# ① 前置（一次，要联网）
bash tools/qemu-ci/install-deps.sh && bash tools/qemu-ci/build-image.sh --demo

# ② 跑六幕（无人交互，约 5.5 分钟）
bash tools/qemu-ci/demo-flow.sh

# ③ 只想自己看一眼桌面：Windows 下双击仓库根目录的 运行系统.cmd
#    （等价于 bash tools/qemu-ci/run-local.sh --gtk）
```

取件地址：六幕截图与 JSON 在 `out/demo-<时间戳>/`；已发布的一份在 `docs/evidence/demo-flow/`。

## 已知限制

- **中文输入依赖 fcitx5**，三步缺一不可；Xwayland 里的老程序走 XIM，候选框位置不总跟随。
- **系统候选面板在 sway 下不上屏**（sway 1.9/wlroots 不映射 `zwp_input_popup_surface_v2`）；
  现用方案是页面内候选条，只作用于自家搜索框与 AI 框。
- **浏览器空间数量受内存限制**：4GB 机同时 **2–3 个重站点**，8GB 可到 5–6 个。
- 办公套件不预装（占位绑 ArtCraft Launcher，按需下载）；无 SMS/OTP 通道，验证码场景走人接管。
- 只测功能与内存，不做 CPU 压测 / 延迟优化。

## 下一步

1. 真机联调（用户已搁置，等机器到位）：真实显卡/鼠标手感、DPMS、合盖休眠。
2. 候选面板：换合成器（labwc/Wayfire）或在 fcitx5 侧走 classicui 独立窗口，二选一。
3. 浏览器空间的内存策略：冻结/回收阈值按真实站点标定（现在只有 4GB 口径的估算）。
4. 多用户与权限隔离（Phase 3）。

## 验收依据

| 项 | 证据 |
| --- | --- |
| 六幕全绿 | `docs/evidence/demo-flow/`（run `demo-20261127-082243`，332 秒 / exit 0）+ `docs/RUN-REPORT.md` |
| 一键 demo 真路径 | `docs/evidence/local-demo/`（双击 `运行系统.cmd` 后现场截的 4 张） |
| 镜像 = 仓库 | `bash tools/qemu-ci/image-parity.sh`（9 项 sha256 全 OK） |
| 中文输入 | `docs/evidence/ime-zh.png`、`docs/evidence/ime-zh-candidates.png` |
| 远程 MCP | `docs/specs/REMOTE.md` 第 4 节（外部客户端实测） |
