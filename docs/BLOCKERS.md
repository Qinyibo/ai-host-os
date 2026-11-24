# 阻塞项与需要拍板的事

## B1. dsh-daemon 无法在 Linux guest 里跑（Phase 1 剩余项）

**要做的**：RFC §6.1 要求 `dsh` 以单一常驻守护进程 `dsh-daemon` 运行，通过 `/ai/*` 读系统状态。

**卡在哪**：

1. npm 上的 `deepseek-harness` 是**占位包**（0.0.1，description 原文：
   "Reserved package name for the DeepSeek Harness TUI project (dsh-tui). The real package will be
   published here when development completes."），没有可用的 Linux CLI。
2. 本机安装的 DSH 是 **Windows 版 Electron 应用**（`DeepSeek Harness.exe` 246MB + `app.asar` 213MB），
   其 `node_modules` 里 6 个原生插件全是 win32-x64 预编译：

   ```text
   @img/sharp-win32-x64/lib/sharp-win32-x64-0.35.5.node
   @koromix/koffi-win32-x64/win32_x64/koffi.node
   node-addon-require-builtin-win32-x64-msvc/prebuilt/win32-x64-msvc-napi-v9.node
   node-pty/prebuilds/win32-x64/conpty.node
   node-pty/prebuilds/win32-x64/conpty_console_list.node
   sherpa-onnx-win-x64/sherpa-onnx.node
   ```

   直接拷进 Linux guest 跑不起来（ABI/平台不匹配）。

**已完成的替代验证**（不是假装 dsh 跑通）：

- `services/dsh-plugins/plugin-fuse-os/` 写好了真实的插件代码（5 个只读工具 + `systemContext()` + 写拒绝）。
- 镜像里装了 node，guest 启动后用**这个插件**读 `/ai`，5 个工具全 PASS、写入被 EROFS 拒绝
  （证据见 `docs/RUN-REPORT.md`「Agent 侧连通」）。
- 也就是说：**"Agent 进程 ↔ /ai 契约" 这段链路已经验证**，缺的只是 dsh 本体的 Linux 构建产物。

**需要决定**：
- A. 拿到 dsh 的 Linux 版本（官方渠道 / 上游源码构建），锁版本号后打进镜像；
- B. Phase 1 先用当前插件 + 轻量 Node 进程代替 dsh-daemon，dsh 接入推到 Phase 2；
- C. 其它（比如只支持 x86_64 Linux 的 dsh CLI 从哪里取，请指定）。

## B2. 空载内存贴着 280MB 红线

- 实测 `free -m used` 274–284MB（多次运行波动），PSS 总和只有 16MB。
- 初步判断大头在内核侧（slab/页表/驱动），不是我们的进程。
- 待做减法：`e2scrub_all.timer`、`apt-daily*`、`fstrim.timer`、udev worker 数、node 是否常驻 CI 镜像。
- 需要确认：**红线按 `free -m used` 还是按"内核+Init+FUSE+dsh 的 PSS 和"**（RFC 原文写 `free -m`，
  但两者差 17 倍，口径不同结论完全不同）。

## B3. bootc spike（Chief 要求 Day 4–5 并行做）

- 已确认 `quay.io` 可达（401=需鉴权，不是黑洞）。
- `quay.io/fedora/fedora-bootc:41` 正在拉取（体积大、速率不稳，后台跑着）。
- 后续步骤：`podman run --privileged ... bootc install to-disk` → 在 QEMU 里起 → 验证 A/B 与回滚。
- 产物路径：`/srv/ai-host-os/bootc-spike/`（不进 git）。结论单独汇报。
