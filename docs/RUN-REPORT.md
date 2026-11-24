# 闭环验证记录（QEMU-CI）

本文件记录"闭环真的跑通了"的证据，不是计划，是实测结果。

## 最近一次通过

| 项 | 值 |
| --- | --- |
| run-id | `20261124T223440` |
| 命令 | `bash /mnt/d/AI-Host-OS/tools/qemu-ci/ci.sh`（完整：契约校验 → 构建镜像 → 启动 → 采集 → 报告） |
| 结果 | exit 0 |
| 证据目录 | `/mnt/d/AI-Host-OS/out/20261124T223440/`（关键文件已拷贝到 `docs/evidence/`） |
| 加速器 / 内存 | `kvm` / 4096 MB / 2 vCPU |
| 镜像 | `ai-host-os-ci.img`，4.0G 表观 / 578M 实占 |
| 宿主侧到探针就绪 | 6.5s（含 timer 的 3s 触发延迟） |

### 开机耗时（systemd-analyze）

```text
Startup finished in 1.311s (kernel) + 759ms (userspace) = 2.070s
graphical.target reached after 740ms in userspace.
```

> firmware / loader 两段在 OVMF + systemd-boot 下取不到（efivars 里没有 `LoaderTimeInitUSec`），
> 所以合计只含 kernel + userspace。宿主侧从 QEMU 进程启动到探针打出 `AI_CI_READY` 是 6.5s
> （含 timer 的 3s 触发延迟），见 `qemu-meta.json`。

### 内存（free -m，4GB 机型）

```text
               total        used        free      shared  buff/cache   available
Mem:            3910         269        3732           4          60        3640
Swap:           3909           0        3909      <- zram0 (zstd, size=ram) 已生效
```

### cgroups v2 资源树（实拍）

```text
ai-core.slice    max=838860800   current=5013504     # 800MB 硬限，当前 4.8MB
ai-ui.slice      max=536870912   current=225280      # 512MB 硬限，当前 220KB
ai-browser.slice max=3145728000  current=204800      # 3000MB 硬限，当前 200KB
cgroup_type=cgroup2fs
cgroup_controllers=cpuset cpu io memory hugetlb pids rdma misc
```

### 健康

```text
journal_err_lines=0
failed units: 无
```

### 引导与设备

```text
sr0    1024M rom
zram0   3.8G disk        [SWAP]
vda       4G disk
├─vda1  512M part vfat   /boot/efi      <- systemd-boot + vmlinuz + initrd
└─vda2  3.5G part ext4   /              <- 只读根尚未做，Phase 4 上 bootc
enp0s3  UP  10.0.2.15/24                <- DHCP 正常
```

### 截屏

![CI 控制台截屏](evidence/screen-20261124T223440.png)

## KPI 对照（RFC §1.3，4GB 老机）

| KPI | 目标 | 实测 | 结论 | 说明 |
| --- | --- | --- | --- | --- |
| 冷启动到服务就绪 | ≤ 5s (SSD) | 2.070s（kernel+userspace） | PASS* | QEMU/KVM + virtio，非真机 SSD；真机数据 Phase 4 |
| 无头空载内存 | ≤ 280MB | 269MB | PASS* | 尚未加载 dsh / ai-fused / 浏览器池 |
| 交互态内存 | ≤ 420MB | 未测 | N/A | 合成器 Phase 3 才有 |
| 单 Chromium 底座 | 180–240MB | 未测 | N/A | Phase 2 |
| 并发空间 2–4 活跃 + 10–15 冻结 | 不 OOM | 未测 | N/A | Phase 2 |
| Ambient GPU < 2% | < 2% | 未测 | N/A | Phase 3 |

`*` 标注的 PASS 只代表"在 QEMU 里达标"，不代表真机达标。

## 复现步骤

```bash
# 1) 依赖（一次）
wsl -d ai-host-build -- bash /mnt/d/AI-Host-OS/tools/qemu-ci/install-deps.sh

# 2) 预检（loop / vfat / ext4 / KVM）
wsl -d ai-host-build -- bash /mnt/d/AI-Host-OS/tools/qemu-ci/preflight.sh

# 3) 完整闭环
wsl -d ai-host-build -- bash /mnt/d/AI-Host-OS/tools/qemu-ci/ci.sh

# 4) 看结果
cat /mnt/d/AI-Host-OS/out/<run-id>/summary.md
```

## 踩过的坑（写下来，别重复踩）

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `podman pull` 超时 | docker.io registry 不可达 | 放弃 registry，debootstrap + `FROM scratch` |
| 镜像构建 25 分钟后失败 | `archive.ubuntu.com` 只有 43 KB/s | 换华为云镜像（实测 44 MB/s） |
| chroot apt 报证书错误 | minbase 没有 ca-certificates | 镜像源用 http |
| QEMU 起来 0.6s 就退出 | QMP unix socket 建在 `/mnt/d`（drvfs 不支持） | 运行态移到 `/srv/ai-host-os/run/` |
| 开机等 90s 才继续 | 内核缺 zram 模块（modules-extra 未装），`dev-zram0.device` 超时 | 装 `linux-modules-extra-*` |
| `systemd-analyze` 报 "Bootup is not yet finished" | 采集服务是 `Type=oneshot`，自身卡住开机事务 | 改 `Type=simple`，一启动即 active |
| slice 目录查不到 | 空 slice 被 systemd 自动回收；且 `ai-core.slice` 实际挂在 `ai.slice` 下 | 采集服务放进 ai-core.slice + 临时探针撑住另外两棵 |
| 脚本里中文变乱码 | PowerShell `Set-Content` 按 ANSI 重编码 | 只用 write/edit 工具改文件 |
