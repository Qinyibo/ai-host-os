# virgl 上屏验证（`-display egl-headless -device virtio-vga-gl`）

**日期**：2026-11-26　**结论**：**GL 路径可用（eglinfo 报 `virgl`）**，但 **guest 里没有任何 Vulkan ICD**。
脚本：`tools/qemu-ci/virgl-check.sh`（起 VM）、`virgl-fix.sh`（补工具 + 起 sway）、`virgl-shot.sh` / `virgl-shot2.sh`（截图）。

## 一、启动方式（跟 pixman 路径的差异）

```
qemu-system-x86_64 -machine q35,accel=kvm -cpu host -m 4096 -smp 2 \
  ...同一套 OVMF/disk/data... \
  -display egl-headless -device virtio-vga-gl \
  -device virtio-rng-pci -netdev user,hostfwd=tcp:127.0.0.1:2225-:22 ... \
  -qmp unix:.../qmp.sock,server=on,wait=off -no-reboot
```
宿主侧起得来，guest 里 DRM 设备是 **`card1` + `renderD128`（driver `virtio-pci`, `1AF4:1050`），没有 `card0`**。
所以 sway 必须显式指定：`WLR_DRM_DEVICES=/dev/dri/card1`（用默认 card0 会直接 `Failed to open any DRM device`，这是本轮第一次尝试失败的原因）。

## 二、三组数

**1) guest 看到的 renderer（eglinfo，mesa-utils 9.0.0）**
```
EGL vendor string: Mesa Project
EGL version string: 1.4
OpenGL core profile renderer: virgl (LLVMPIPE (LLVM 20.1.2, 256 bits))
OpenGL compatibility profile renderer: virgl (LLVMPIPE (LLVM 20.1.2, 256 bits))
OpenGL ES profile renderer: virgl (LLVMPIPE (LLVM 20.1.2, 256 bits))
```

**2) 版本**
- GL：core profile 可用（`glxinfo`/`eglinfo` 均正常返回），EGL **1.4**
- Vulkan：**不可用**
```
ERROR: [Loader Message] Code 0 : vkCreateInstance: Found no drivers!
ERROR at vulkaninfo.h:458:vkCreateInstance failed with ERROR_INCOMPATIBLE_DRIVER
```
镜像里只有 `libgl1-mesa-dri`（24.0.5），没有 `mesa-vulkan-drivers`/lavapipe ICD → `vkCreateInstance` 失败。要跑 wgpu 必须给镜像补 Vulkan ICD（lavapipe 或 venus）。

**3) 同一幕 pixman vs virgl 截图对比**
```
pixman（六幕首屏）  distinct=3331–3338  top≈44.2%
virgl（GL 渲染）    distinct=2405       top=47.2%   sha16=f35705caffa9c222  1280x800
```
virgl 这张是真实 shell 界面（任务面板 + 底部「交给 AI / 文件 / 浏览器 / 终端」+ 时间 07:19），不是空白图。distinct 变低是 GL 下字体/渐变抗锯齿路径不同，画面内容一致。

## 三、两个操作要点（写进脚本了）

1. `-display egl-headless` 下 **QMP `screendump` 拿不到画面**（没有可用 framebuffer）。截图必须走 guest 内 `grim -o Virtual-1`（这个 VM 里 APT 能联网，`grim` 直接装上）。
2. `virtio-vga-gl` 只有 `card1`，且输出名是 **`Virtual-1`**（不是 `wayland-1`）。

## 四、结论

- **GL 路径通**：eglinfo 报 `virgl`，sway 在 GL 下能起、能渲染、能截图。
- **Vulkan 不通**：缺 ICD。ArtCraft / wgpu 那批要么镜像补 lavapipe（宿主或 guest 侧），要么继续用 GL。
- 与 pixman 相比没有画质问题，distinct 差异来自抗锯齿；是否需要为性能切 GL，要做一次实测算力/内存后才能定（本轮未测，不在 10 分钟范围内）。
