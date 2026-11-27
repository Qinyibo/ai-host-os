# 亲手跑起来（本机 demo）

这是一台**有真桌面**的 AI 主机：开机进 sway 会话——壁纸 + 左侧 4 个图标（文件 / ArtCraft / 终端 / 设置）
+ 右下角「AI 主机」胶囊；点胶囊展开成面板（开始菜单 + 跟 AI 说），应用窗口默认浮动。
**没有 GNOME/KDE，也不需要**：整台机器的界面只有这一套。

> 2026-11-27 更新：早前这页写的是"没有桌面、只有命令行"，那是 Phase 1 的状态，已经不成立。
> 如果你双击后看到的是黑色文字控制台，先看 [`../DEVELOPMENT.md`](../DEVELOPMENT.md) 第 6 节「常见失败」
> 最后两条（`virtio-vga` 会枚举成 `card1`，kiosk 单元的 `card0` 条件会把桌面跳过）。

## 一、怎么启动

### 方式 1：双击（推荐）

在资源管理器里双击：

```
D:\AI-Host-OS\运行系统.cmd
```

第一次会先构建 demo 镜像（约 3 分钟），之后开窗口；进桌面约 40 秒。

### 方式 2：命令行

```powershell
# 默认无窗口（不弹任何窗口，不干扰宿主桌面）——本文件里的脚本化调用都用这个
wsl -d ai-host-build -- bash /mnt/d/AI-Host-OS/tools/qemu-ci/run-local.sh

# 想看屏幕就加 --gtk：GTK 窗口会经 WSLg 弹到 Windows 桌面（开机早期是白屏，属正常）
wsl -d ai-host-build -- bash /mnt/d/AI-Host-OS/tools/qemu-ci/run-local.sh --gtk
```

> 注意：`运行系统.cmd` 会自动带 `--gtk`，所以你双击它仍然照常开窗口；
> 而自动化脚本（`verify-local-demo.sh`、各类 probe）走默认无窗口，不会在你屏幕上留白块。

GTK 窗口起不来（WSLg 没开）时：

```powershell
# 用 VNC：先装 TigerVNC/RealVNC，连 127.0.0.1:5901
wsl -d ai-host-build -- bash /mnt/d/AI-Host-OS/tools/qemu-ci/run-local.sh --vnc

# 完全没有图形：只走串口，用日志看
wsl -d ai-host-build -- bash /mnt/d/AI-Host-OS/tools/qemu-ci/run-local.sh --serial
```

## 二、登录方式

**root 免密自动登录**（仅 demo 镜像；CI 和产品镜像不是这个行为）。
窗口里会直接出现：

```
AI-Host-OS DEMO - headless only, no graphical desktop (Phase 3)
...
root@ai-host-ci:~#
```

串口控制台（ttyS0）仍是普通 `login:`，需要 root；demo 镜像里 root 未设密码，串口请走 tty1。

## 三、会看到什么

- 一屏横幅：明确写着这是 headless demo、没有桌面
- root shell 提示符
- `/ai` 已经挂成 FUSE（只读），里面是**真实主机数据**

## 四、可以试的命令

```bash
cat /ai/system/info        # CPU/内存/zram/温度/电池，全部来自真实 /proc 与 /sys
cat /ai/tasks/summary      # 任务看板数据（Phase 2 之前是空任务）
ls /ai/system /ai/tasks    # 虚拟目录树
mount | grep /ai           # fuse.ai-fused, ro
systemd-analyze            # 开机耗时（kernel + userspace ≈ 2.1s）
free -m                    # 内存与 zram swap（3909MB）
dsh --version              # DeepSeek Harness 0.2.2-rc.5（headless profile）
```

试一下写保护：

```bash
echo hi > /ai/system/info   # Read-only file system（这是设计，不是 bug）
```

## 五、怎么退出

```bash
poweroff
```

或者直接关掉 QEMU 窗口（不会影响磁盘镜像：每次运行都基于只读镜像 + qcow2 覆盖层）。

## 六、可能踩的坑

| 现象 | 原因 / 处理 |
| --- | --- |
| `Display 'gtk' is not available` | 缺 `qemu-system-gui`：`apt-get install -y qemu-system-gui`（已装） |
| 没有窗口弹出 | WSLg 未启用 → 用 `--vnc`；Windows 上连 `127.0.0.1:5901` |
| VNC 连不上 | WSL2 端口隔离，用 `--serial` 或在 Windows 侧 `netsh interface portproxy` 转发 |
| 窗口里字体是方框 | 控制台字体没有 CJK 字形（demo 横幅已全部改成 ASCII） |
| 想重置 | 删掉 `/srv/ai-host-os/run/local-demo/disk.qcow2` 即可（镜像本身不动） |
| 卡在登录 | root 免密自动登录只对 tty1 生效；串口是普通 login |

## 七、镜像与目录

| 内容 | 路径 |
| --- | --- |
| demo 镜像 | `/srv/ai-host-os/images/ai-host-os-demo.img`（6G 表观 / 2.1G 实占） |
| 每次运行的覆盖层 | `/srv/ai-host-os/run/local-demo/disk.qcow2` |
| 串口日志 | `/srv/ai-host-os/run/local-demo/serial.log` |
| 自动验收脚本 | `tools/qemu-ci/verify-local-demo.sh`（起机 → 发键盘 → 截屏 → 关机） |

CI 用的镜像和目标始终是 `ai-host-os-ci.img` 与 `ci.sh`，**demo 路径不参与任何 CI 断言**。

## 八、自动验收证据（已跑过）

```bash
wsl -d ai-host-build -- bash /mnt/d/AI-Host-OS/tools/qemu-ci/verify-local-demo.sh
```

产出：

- `docs/evidence/demo-01-login.png` —— 登录/提示符
- `docs/evidence/demo-02-command.png` —— 键盘输入 `cat /ai/system/info` 后的真实输出
  （里面能看到 `"total_mb": 3910`、`"hostname": "ai-host-ci"`、`"kernel": "6.8.0-31-generic"`）

## 镜像包清单变更（2026-11-25 起）

改过 `tools/qemu-ci/build-image.sh` 里的 apt 包清单（例如新增 `btrfs-progs`）后，
必须**带 `--force-base` 重建一次**成品 rootfs：

```bash
bash tools/qemu-ci/build-image.sh --force-base      # 或 HOT=1 ... --hot --force-base
```

原因：成品 rootfs 有缓存（`PROVISION_VER`），不加 `--force-base` 会直接复用旧包集合，
镜像里就缺新包。CI 里已有硬断言兜底（`metrics.btrfs.ok`：没有 3 个 btrfs 子卷整轮 FAIL），
但别靠它兜底，构建时就该带上。
