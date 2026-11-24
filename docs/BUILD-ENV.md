# 构建环境记录（ai-host-build / WSL2）

采集命令：

```bash
wsl -d ai-host-build -- bash /mnt/d/AI-Host-OS/tools/qemu-ci/env-report.sh
```

## 主机

| 项 | 值 |
| --- | --- |
| 发行版 | Ubuntu 24.04 LTS（WSL2 专用发行版 `ai-host-build`，与内核/ROM 编译用的 `Ubuntu-24.04` 完全隔离） |
| 内核 | 6.18.58.1-microsoft-standard-WSL2 |
| vCPU | 20 |
| 内存 | 31883 MB |
| 根分区可用 | 954G（镜像、rootfs 缓存、QEMU 运行态都放这里） |
| 仓库挂载 | `/mnt/d/AI-Host-OS` 可写 |

## 工具版本

| 工具 | 版本 |
| --- | --- |
| qemu-system-x86_64 | QEMU emulator version 8.2.2 (Debian 1:8.2.2+ds-0ubuntu1.18) |
| qemu-img | 8.2.2 |
| podman | 4.9.3（storage driver: overlay） |
| debootstrap | 1.0.134ubuntu2 |
| python3 | 3.12.3 |
| jsonschema | 4.10.3 |
| git | 2.43.0 |
| jq | 1.7 |
| make | GNU Make 4.3 |
| sgdisk | GPT fdisk 1.0.10 |
| losetup | util-linux 2.39.3 |
| OVMF | `/usr/share/OVMF/OVMF_CODE_4M.fd` + `OVMF_VARS_4M.fd`（edk2 4MB 变体） |

## 虚拟化与存储

| 项 | 值 | 说明 |
| --- | --- | --- |
| `/dev/kvm` | 存在且可写 | QEMU 用 `-accel kvm -cpu host`；缺失时脚本自动降级 TCG |
| cgroup | `cgroup2fs`，控制器 `cpuset cpu io memory hugetlb pids rdma` | 支持 v2 资源树与 memory.max |
| loop 设备 | `/dev/loop0` 可用，`losetup -P` 分区扫描正常 | 磁盘镜像用 loop 分区 + ext4/vfat 挂载验证过 |
| 文件系统挂载 | ext4 / vfat 可写 | `preflight.sh` 全绿 |

## 网络事实（影响选型）

| 目标 | 结果 |
| --- | --- |
| `archive.ubuntu.com:80` | 可访问，但大包速率不稳定（475MB 的 linux-firmware 实测 ~45 KB/s） |
| `registry-1.docker.io:443` | **不可达**（`dial tcp ... i/o timeout`），`podman pull` 失败 |
| DNS | 解析 docker.io 得到的是异常地址，拉镜像这条路直接放弃 |

**结论**：镜像构建走 `debootstrap`（Ubuntu 归档）+ `podman build FROM scratch`（离线），
不依赖任何容器 registry。以后能访问 quay.io 时只需把 `os-image/Containerfile` 的 `FROM` 换成
`quay.io/fedora/fedora-bootc:<ver>`，下层脚本不变。

## 安装命令（可复现）

```bash
wsl -d ai-host-build -- bash /mnt/d/AI-Host-OS/tools/qemu-ci/install-deps.sh
# 安装：build-essential make git jq curl qemu-system-x86 qemu-utils ovmf podman uidmap
#       slirp4netns debootstrap python3-jsonschema python3-jinja2 file xz-utils zstd cpio
#       dosfstools e2fsprogs uuid-runtime netcat-openbsd iproute2 procps
```

日志：`/srv/ai-host-os/logs/apt-install.log`
