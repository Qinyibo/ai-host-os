# os-image — L0 极简不可变底座

RFC §3：主线内核 + 精简 systemd + zram(zstd) + cgroups v2 + 只读根 + A/B 回滚。

## 现状（Phase 1）

| 项 | 状态 |
| --- | --- |
| 内核 | Ubuntu 6.8.0-31-generic（主线衍生），systemd-boot 直启，OVMF 引导 |
| 分区 | GPT：`p1` ESP(FAT32, 512M) + `p2` root(ext4) |
| zram | `systemd-zram-generator`，`zram-size = ram`，`zstd`，swap-priority 100 |
| cgroups v2 | `ai-core.slice` / `ai-ui.slice` / `ai-browser.slice` 开机即建，限额见下 |
| sysctl | `sysctl.d/99-ai-host.conf`（swappiness=120、page-cluster=0…） |
| 合盖不断网 | `systemd/logind.conf.d/ai-host.conf`（`HandleLidSwitch=ignore`） |
| 只读根 + A/B | **未做**（Phase 4 才上 bootc/OSTree 回滚） |

## 文件

```text
Containerfile              # 从 debootstrap rootfs 叠出 OCI 镜像（当前 FROM scratch）
sysctl.d/99-ai-host.conf   # 内核调优
systemd/slices/*.slice     # 三棵 cgroup v2 资源树
systemd/logind.conf.d/     # 合盖策略
systemd/network/           # QEMU-CI 的 DHCP 网卡
```

## 资源树（RFC §3.2）

| slice | MemoryMin | MemoryHigh | MemoryMax | CPUWeight |
| --- | --- | --- | --- | --- |
| `ai-core.slice` | 256M | 512M | 800M | 200 |
| `ai-ui.slice` | 64M | 300M | 512M | 150 |
| `ai-browser.slice` | 128M | 2400M | 3000M | 80 |

## 构建

```bash
bash tools/qemu-ci/build-image.sh            # 复用缓存
bash tools/qemu-ci/build-image.sh --force-base   # 改内核/配置后强制重建成品层
FIRMWARE=1 bash tools/qemu-ci/build-image.sh # 真机镜像：加 linux-firmware（+475MB）
```

产物：`/srv/ai-host-os/images/ai-host-os-ci.img`（4G 表观）

## 待拍板（RFC §10.2 D1）

L0 底座发行版：当前用 Ubuntu + debootstrap 是因为 `docker.io registry` 不可达；
能访问 quay.io 后切 `FROM quay.io/fedora/fedora-bootc:<ver>`，上层脚本与契约不变。
**这个方向需要用户确认。**
