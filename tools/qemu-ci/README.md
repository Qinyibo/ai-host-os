# tools/qemu-ci — AI 自验证闭环

> RFC §9.1 的实现：AI 改完代码不用问人，自己构建镜像、自己开机、自己抓指标、自己读日志定位问题。

## 一条命令

```bash
# 在 WSL 发行版 ai-host-build 里执行
bash /mnt/d/AI-Host-OS/tools/qemu-ci/ci.sh
```

流程：`契约校验 → 构建镜像 → 4GB QEMU 启动（OVMF + virtio）→ 抓 systemd-analyze / free -m /
journald err / cgroup 限额 / 控制台截屏 → 解析成 metrics.json + summary.md → guest 自动关机`。

结果落在 `仓库/out/<run-id>/`。

## 脚本

| 脚本 | 作用 | 关键产物 |
| --- | --- | --- |
| `install-deps.sh` | 装构建依赖（qemu/podman/debootstrap/OVMF/校验库） | 日志 `/srv/ai-host-os/logs/apt-install.log` |
| `env-report.sh` | 记录环境版本证据 | 直接看输出 |
| `preflight.sh` | 预检 loop/分区/文件系统挂载与 KVM | 失败就先修环境，不浪费时间构建 |
| `build-image.sh` | debootstrap → `podman build`（os-image/Containerfile）→ GPT 磁盘（ESP+root）→ systemd-boot | `/srv/ai-host-os/images/ai-host-os-ci.img` |
| `run-qemu.sh` | 4GB QEMU 启动、串口采集、QMP 截屏、等 guest 关机 | `serial.log`、`screen.png`、`qemu-meta.json` |
| `parse-report.py` | 串口日志 → 结构化指标 + KPI 对照 | `metrics.json`、`summary.md` |
| `ci.sh` | 上面全部串起来 | `out/<run-id>/` |
| `inspect-image.sh` | 只读挂载镜像核对内容（不修改镜像） | 单元/配置/slice 清单 |
| `qmp-screendump.py` / `ppm2png.py` | QMP 截屏 + 纯标准库转 PNG | 无需 ImageMagick |

## 设计要点

1. **运行态放 Linux 侧**：qcow2 overlay、OVMF_VARS、串口日志、QMP socket 都在
   `/srv/ai-host-os/run/<run-id>/`。`/mnt/d` 是 drvfs，不支持 unix socket。
2. **原始镜像只读复用**：每次跑用 qcow2 overlay 叠在上面，CI 之间互不污染。
3. **采集探针不进开机事务**：`ai-ci-collect.timer`（`OnBootSec=3s`）触发，否则
   `systemd-analyze` 永远回 "Bootup is not yet finished"。
4. **两层 rootfs 缓存**：`minbase` 一次联网；内核/配置改动用 `PROVISION_VER` 触发重建，
   不必重新下 300MB。
5. **镜像源可换**：默认 `http://mirrors.huaweicloud.com/ubuntu`（实测 44 MB/s）；
   `MIRROR=https://...` 可覆盖。官方 `archive.ubuntu.com` 只有 43 KB/s，别用。
6. **失败可诊断**：任一步失败都保留 `serial.log` / `qemu.stdout.log` / `build.txt`，
   AI 直接读就能定位。

## 常用变体

```bash
bash ci.sh --skip-build        # 复用镜像，只重跑启动与采集
bash ci.sh --mem 8192          # 8GB 机型目标
PROVISION_VER=3 bash build-image.sh   # 改了内核/配置后强制作品层
bash run-qemu.sh out/manual 4096      # 单独跑一次启动
```

## 已知限制（Phase 1）

- 截屏内容目前是 guest 控制台横幅：合成器在 Phase 3 才落地，届时换成合成器画面。
- `systemd-analyze` 的 firmware 段是 OVMF，不等于真机 UEFI 耗时；真机数据 Phase 4 采集。
- 无网络入站：故意不做端口转发，CI 只验证本地执行链路。
