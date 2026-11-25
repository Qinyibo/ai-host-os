# 显示栈 spike（Phase 3 合成器可行性）

日期：2026-11-25　镜像：`ai-host-os-hot.img`　VM：`tools/qemu-ci/display-spike.sh`（独立图形 VM，不碰无头 CI）
截图：`docs/evidence/disp-A-fb-color.png`、`disp-B-software-frame.png`、`disp-C-cage-black.png`

## A. QEMU 显示栈探测 —— **通**

- 设备：`-device virtio-gpu-pci`，guest 出现 `/dev/dri/card0`、`/dev/dri/card1`、`renderD128`；
  `virtio_gpu` 模块加载；`/sys/class/drm/card1-Virtual-1/status=connected`。
- `modetest -c`：打开 `virtio_gpu`，connector `Virtual-1` connected，26 个模式。
- 直接 fb 写屏：`/dev/fb0` 1280×800×32，写满 `#E03040` → QMP 截图中心像素 **(224,48,64)**，
  证明 **DRM/KMS + dumb framebuffer 纯软件路径可用**。
- 证据：`disp-A-fb-color.png`（整屏纯色）。

## B. Smithay 最小合成器 —— **未落地（被同一 GL 缺口卡住）**

- 结论先说：这台 QEMU（`qemu-system-x86_64` 8.x，**未编译 OpenGL 支持**）里
  `-device virtio-gpu-gl-pci` 直接报 `opengl is not available`，
  `-device virtio-gpu-pci,gl=on` 报 `Property ...gl not found`。
- 因此 guest 没有可用 GLES：Mesa 无 `virtio_gpu_dri.so`，`eglInitialize` 失败
  （`DRI2: failed to create screen`）。Smithay 的 DRM 合成器默认走 GBM+EGL，
  与 C 的失败点相同；pixman renderer 分支未在本次 spike 内验证。
- 本次实际验证的是**同一底层栈的软件路径**：直接 DRM dumb buffer 逐像素画
  （底栏 `#f7f5ed`、主色块 `#355749`、点阵文字 `AI HOST OS`），QMP 截图见
  `disp-B-software-frame.png`，像素校验：bg `(245,243,234)`、accent `(53,87,73)`、
  text `(40,52,44)`、bar `(247,245,237)`。
- 结论：**「无 GL 的软件合成器」可行**（dumb buffer + CPU 绘制），
  但 Smithay 官方 DRM 组合未在本次跑通，需先解决 EGL/GBM（见 §回退条件）。

## C. cage + Chromium kiosk —— **不通（EGL 初始化失败）**

- `cage 0.1.5`（wlroots 0.17）启动即失败：
  `Failed to initialize EGL` → `Failed to create DRM backend`；
  加 `WLR_RENDERER_ALLOW_SOFTWARE=1`、`LIBGL_ALWAYS_SOFTWARE=1`、
  `WLR_DRM_DEVICES=/dev/dri/card1` 均无效（wlroots 0.17 的 DRM 后端只支持 GLES2）。
- Chromium 本身能起来（`cage` 进程在、chrome 子进程 10 个），但因没有可用
  合成器输出，QMP 截图全黑：`disp-C-cage-black.png`（1280×800 全 0）。
- 内存（有进程但无输出时）：cage ≈107MB、chrome 全进程 ≈888MB、整机 used ≈631MB —
  这个数**不能当作上屏后的正式预算**，只是「Chrome 起来」的量级参考。

## 回退条件 / 下一步（二选一）

1. **让 QEMU 有 GL**：宿主重编 qemu 带 `--enable-opengl` + virglrenderer，或改用
   `-vga virtio -display gtk,gl=on`；再重跑 C（cage）与 B（Smithay GBM+EGL）。
2. **走纯软件合成**：按 B 的 dumb buffer 路径自研最小合成器（不依赖 EGL），
   先支持纯色/位图/窗口贴图，再考虑 xdg-shell 与 Chromium（Chromium 必须有 GL/Wayland
   合成器才能上屏，因此软件合成器还要自己做 SHM 路径给 Web 内容）。

**建议**：优先做 1（成本最低、能立刻验证「页面能上屏」）；软件合成器作为 Plan B，
在 1 失败或真机无 GPU 时再投入。
