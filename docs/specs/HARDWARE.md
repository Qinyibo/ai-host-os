# 真机硬件要求与刷写流程（Phase 3 准备，不在本轮实机验证）

> 状态：准备稿。本轮只在 QEMU/KVM 验证，**真机未上**（等用户在场）。
> 刷写脚本：`tools/qemu-ci/write-usb.sh`；镜像：`/srv/ai-host-os/images/ai-host-os-demo.img`

## 1. 最低硬件

| 项 | 要求 | 说明 |
| --- | --- | --- |
| CPU | x86_64，2 核起（推荐 4 核 N100 级） | 需要 VT-x/AMD-V；QEMU 里已在 2 vCPU 验证 |
| 固件 | **UEFI**（支持从 U 盘启动） | GRUB A/B 回滚依赖 EFI 分区 + grubenv；Legacy BIOS 不支持 |
| 内存 | 4GB（最低 3GB 会明显吃紧） | 空载 ~2.3s 启动 / ~290MB 空载；shell + 5 空间 ≈ 233MB PSS |
| 系统盘 | **最低 8GB**，建议装机后仍留 ≥4GB 空闲 | 整盘 GPT：ESP 512MB + root ext4。6GB 盘装完基础应用后 pcmanfm 实测只剩 `Free space: 1.6 GiB (Total: 5.3 GiB)`，而 ArtCraft 单个应用 18–68MB，轻度办公装几个就满 |
| 数据盘 | **第二块盘 8GB+**（推荐 16GB） | btrfs 数据卷：@state/@work/@artifacts，qgroup 2G/4G |
| 显卡 | 支持 DRM/KMS；有 GPU 更好 | 真机 GL/virgl 路径**必须重跑**，不能拿 QEMU 软件渲染当结论 |
| 网络 | 有线优先；Wi-Fi 需固件 | 真机 + Tailscale MagicDNS 联调阶段允许恢复 systemd-resolved（D8） |
| 键盘 | 标准 USB/HID | 中文 IME 需要 fcitx5（未在 QEMU 内验证，见 OPEN-QUESTIONS） |

## 2. 刷写（U 盘）

```bash
# 1) 生成 demo 镜像（含 ai-fused + 浏览器池 + 桌面 shell）
bash tools/qemu-ci/build-image.sh --demo

# 2) 找 U 盘设备（必须是可移动设备，RM=1）
lsblk -o NAME,SIZE,RM,MOUNTPOINT

# 3) 写入（脚本会拒绝系统盘/非可移动设备；误判时需显式 --force）
bash tools/qemu-ci/write-usb.sh /dev/sdX
```

## 2b. 磁盘预算（2026-11-26 定）

- **最低磁盘 8GB；装完系统后建议仍留 ≥4GB 空闲**（ArtCraft 按需下载，一个应用 18–68MB）。
- 6GB 盘实测（`pcmanfm` 状态栏）：`Free space: 1.6 GiB (Total: 5.3 GiB)` —— 不够轻度办公，已把
  `DISK_SIZE` 默认从 6G 提到 **8G**（`tools/qemu-ci/lib.sh`）。
- 镜像侧只装「一个应用的壳」：ArtCraft Launcher 37.5MB，17 个应用由用户在 launcher 里按需下载。
- 精简口径：`vulkan-tools` 不进镜像；`mesa-vulkan-drivers` 只留 `lvp_icd`（删 intel/intel_hasvk/radeon/virtio
  共 42.1MB）；`apt-get clean` + 清 `/var/lib/apt/lists`（111MB）+ 裁 `/usr/share/doc`、`/usr/share/man`。

## 3. 首次启动检查清单
1. UEFI 里选 U 盘启动；应看到 GRUB「AI Host OS」菜单并自动进入。
2. `systemd-analyze` 开机 ≤5s（SSD）。
3. `cat /ai/system/info` 有 JSON；`mount | grep -E ' /ai | /work '` 两个 FUSE 挂载。
4. `ls /dev/dri` 有 card0/renderD128；`cat /sys/class/drm/*/status` 至少一个 connected。
5. 数据卷：`mount | grep btrfs` 三条；`btrfs subvolume list /var/lib/ai-host` 三个子卷。
6. 桌面 shell：`cat /run/ai-host/ui.port` 得到端口，`curl "http://127.0.0.1:$port/?token=$(cat /run/ai-host/ui.token)"` 返回页面。
7. 回滚演练：`docs/RUN-REPORT.md` 的 GRUB A/B 流程（真机需人工确认一次落槽）。

## 4. 已知限制（真机前必须知道）

- **中文显示**：镜像未打包 CJK 字体（体积考虑），当前中文渲染为方块；需选 `fonts-noto-cjk` 子集或按需安装。
- **GL 路径**：QEMU 构建无 OpenGL，仅验证了 wlroots pixman 软件渲染；真机需重跑 cage/Smithay 的 GL 路径。
- **Tailscale**：未联调；真机阶段需要用户账号授权（不引入付费 API Key 的 IM）。
- **12h soak**：只在骨架层验证（`soak.sh --probe-only` 5/5），未跑满 12 小时。

## 1b. 4GB 内存预算（项目目标，2026-11-26 定）

**4GB 是绝对目标**；优先级是 **AI 能流畅用 > 网页能开几个**。网页多了就
「拿效率换内存」——驱逐、排队、重建都接受。**12 个店不是 4GB 的目标场景**（16GB 机型）。

| 项 | 预算 | 依据 |
|---|---|---|
| 系统（内核/服务/索引器按需） | ~300MB | 实测空载 used_cold_idle 273–294MB |
| 桌面 shell 浏览器（有头，常驻） | ~170MB | Q2 实测 shell 增量 +27MB（PSS 156 vs 129），真机 GL 待重跑 |
| AI 运行时 dsh（任务时峰值） | ~330MB | 任务峰值实测（1 个任务） |
| 浏览器业务空间（常驻预算） | ~600MB | 轻页面 14–20MB/空间；重站点单 tab 数百 MB，只能 1–2 个 |
| 余量（页缓存/zram/突发） | ~2.5GB | 剩给缓存与突发，不用满 |

**判据**：4GB 机型上「1 个 AI 任务 + 2 个重站点空间」同时跑，**不 OOM、AI 任务不失败**。
这条比「能开 12 个店」重要得多。

**内存紧张时的牺牲顺序**：先弃网页，绝不弃 AI。
- 水位阀：`used > 70%` 自动驱逐最久未用的非钉住空间（`space.evicted{reason=watermark}`）
- OOM 保护（cgroup 层）：`ai-fused` `oom_score_adj=-500`、`dsh-daemon=-300`；
  `ai-browserd`/`ai-shell-kiosk` 为正值（先被杀）
- **多实例叠加要防**：同机同时开两个 4GB QEMU + 构建，宿主占用实测到 8.7GB；
  真机/构建机建议 ≥8GB，且同一时刻只跑一个内存密集任务
