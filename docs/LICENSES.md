# 许可证核验表（LICENSE AUDIT）

> 这张表的每一行都要能被第三方独立复核：**版本**来自镜像 rootfs 缓存层的 `dpkg status`（v13，共 549 个包），
> **license 字符串**取自 Ubuntu noble 源包的 Debian `copyright`（DEP-5）原文，原文都存进 `docs/licenses/`，
> **出处 URL** 给的是上游发布页 / Ubuntu 包页，**用它的哪个能力**写的是本系统真实调用点。

## 0. 一条必须知道的事实

镜像构建时裁掉了 `/usr/share/doc`（约 40MB，见 `tools/qemu-ci/build-image.sh`）。
**因此对外分发镜像时，必须同时附带 `docs/licenses/`（或把本目录打进同一个外层压缩包）。**
缺了它，Debian 系包的版权声明就不随二进制一起分发，这是合规硬要求，不是文档细节。
`docs/THIRD-PARTY.md` 是给人看的汇总，本文件是可复核的逐条台账。

## 1. 桌面与会话

| 包名 | 镜像内版本 | license（原文写法） | 出处 URL | 用它的哪个能力 | 许可原文 |
| --- | --- | --- | --- | --- | --- |
| sway | 1.9-1build2 | Expat | https://github.com/swaywm/sway | 桌面会话合成器（真窗口、浮动、收藏夹面板几何） | `docs/licenses/sway.copyright.txt` |
| seatd | 0.8.0-1 | Expat | https://git.sr.ht/~kennylevinsen/seatd | 让非 root 的 `ai-shell` 拿到 DRM master | `docs/licenses/seatd.copyright.txt` |
| grim | 1.4.0+ds-2build2 | Expat | https://sr.ht/~emersion/grim | 六幕截图（合成器输出，不是 QMP framebuffer） | `docs/licenses/grim.copyright.txt` |
| foot | 1.16.2-2build1 | Expat | https://codeberg.org/dnkl/foot | 终端（Wayland 原生） | `docs/licenses/foot.copyright.txt` |
| pcmanfm | 1.3.2-4build2 | GPL-2+ | https://github.com/lxde/pcmanfm | 文件管理器 | `docs/licenses/pcmanfm.copyright.txt` |
| mpv | 0.37.0-1ubuntu4 | LGPL-2.1+ | https://github.com/mpv-player/mpv | 视频播放 | `docs/licenses/mpv.copyright.txt` |
| libavcodec60 / libavformat60 / libavutil58 / libswscale7 | 7:6.1.1-3ubuntu5 | LGPL-2.1+ | https://ffmpeg.org | mpv 的解码后端（镜像里没有 ffmpeg CLI，只有库） | 未存（体积大）；见 https://ffmpeg.org/legal.html |
| imv | 4.4.0-1build3 | Expat | https://sr.ht/~exec64/imv/ | 图片浏览 | `docs/licenses/imv.copyright.txt` |
| xarchiver | 1:0.5.4.22-1build2 | GPL-2+ | https://github.com/ib/xarchiver | 压缩/解压 GUI | `docs/licenses/xarchiver.copyright.txt` |
| ouch | 0.8.3（上游静态二进制） | MIT | https://github.com/ouch-org/ouch | 全格式压缩 CLI | `docs/licenses/ouch.LICENSE.txt` |
| nftables | 1.0.9-1build1 | GPL-2 | https://www.netfilter.org/projects/nftables/ | 防火墙（默认 drop + 22/8080 仅 LAN） | `docs/licenses/nftables.copyright.txt` |
| mesa-vulkan-drivers | 24.0.5-1ubuntu1 | MIT（含第三方：LLVM Apache-2.0 WITH LLVM-exception、SGI-B-2.0 等） | https://docs.mesa3d.org | **lavapipe**（LLVM 软件 Vulkan）：ArtCraft 那批 wgpu 必需 | 未存（体积大）；上游 `COPYING` |
| libvulkan1 | 1.3.275.0-1build1 | Apache-2.0 | https://github.com/KhronosGroup/Vulkan-Loader | Vulkan loader 与 ICD 枚举 | 未存（体积大）；上游 `LICENSE.txt` |
| python3-qrcode | 7.4.2-4 | BSD-3-clause | https://github.com/lincolnloop/python-qrcode | 屏幕上「AI 接入」那行的二维码（本地生成，不联网） | `docs/licenses/python3-qrcode.copyright.txt` |
| jq | 1.7.1-3build1 | MIT | https://jqlang.github.io/jq/ | 演示脚本解析 `/ai/*` 的 JSON | `docs/licenses/jq.copyright.txt` |

## 2. 底座

| 包名 | 镜像内版本 | license | 出处 URL | 用它的哪个能力 | 许可原文 |
| --- | --- | --- | --- | --- | --- |
| linux-image-6.8.0-31-generic | 6.8.0-31.31 | GPL-2.0（含部分二进制固件例外） | https://kernel.org | 内核 | 上游 `COPYING` |
| systemd（及 systemd-zram-generator） | 255.4-1ubuntu8 | LGPL-2.1+ | https://systemd.io | init、units、zram | 上游 `LICENSE.LGPL2.1` |
| nodejs | 18.19.1+dfsg-6ubuntu5 | MIT + 第三方（V8: BSD-3，OpenSSL: Apache-2.0） | https://nodejs.org | 服务侧脚本运行时 | 上游 `LICENSE` |
| Chromium（Playwright 捆绑 build 1148） | 131.0.6778.33 | BSD-3-Clause + 第三方组件（各自许可） | https://www.chromium.org / https://playwright.dev | 浏览器池与桌面 shell 的 app 窗口 | 上游 `chrome://credits` 与 `LICENSES.chromium.html` |

## 3. 输入法（随镜像安装，独立包，不静态链接）

| 包名 | 镜像内版本 | license | 出处 URL | 用它的哪个能力 | 许可原文 |
| --- | --- | --- | --- | --- | --- |
| fcitx5 | 5.1.7-1build3 | LGPL-2.1+ | https://fcitx-im.org | 中文输入法框架（**已接通**，系统级实测打出「你好」，见 `docs/OPEN-QUESTIONS.md` Q3b） | 上游 `LICENSE` |
| fcitx5-chinese-addons | 5.1.3-1build3 | LGPL-2.1+ | https://github.com/fcitx/fcitx5-chinese-addons | 拼音引擎 | 上游 `LICENSE` |

## 4. 字体

### OPPO Sans 4.0 —— 未修改、可撤销

| 项 | 内容 |
| --- | --- |
| 版本 / 文件 | OPPO Sans 4.0 / `os-image/fonts/oppo-sans/OPPO Sans 4.0.ttf`（22,741,096 字节，sha256 `6c7d5864c661516e1f400d9f21e4297f2e2a0719909691e29607cc4ef484a9f4`） |
| license | **OPPO Sans Fonts License Agreement（revocable / 可撤销）** |
| 出处 URL | https://coloros-website-cn.allawnfs.com/font/OPPO_Sans_4.0.zip（下载需 `Referer: https://www.coloros.com/article/A00000074/`） |
| 用它的哪个能力 | 系统 UI 字体（标题栏、面板、桌面文字） |
| **未修改** | **不子集化、不改字形、不改元数据**（许可证第 2 条第 2 款禁止修改） |
| 许可原文 | `os-image/fonts/oppo-sans/OPPO Sans 4.0 License Notice.txt`（随镜像安装到 `/usr/share/fonts/opentype/oppo-sans/`） |
| **可撤销的应对** | 许可证可撤销，因此不把它当唯一字体：同时保留 Noto Sans SC 子集（OFL-1.1，可自由分发）作为回退，撤销时换一个字重打包即可 |

### Noto Sans CJK SC（子集，回退字体）

| 项 | 内容 |
| --- | --- |
| 文件 | `os-image/fonts/NotoSansSC-Regular-subset.otf`（3.1MB，GB2312 汉字 6763 + ASCII + 常用标点，共 7543 字符） |
| license | SIL Open Font License 1.1（OFL-1.1，允许子集化与再分发） |
| 出处 URL | https://github.com/notofonts/noto-cjk （Ubuntu `fonts-noto-cjk` 源） |
| 用它的哪个能力 | OPPO Sans 的回退；OPPO 许可被撤销时中文仍能显示 |

## 5. 应用商店（只装启动器，17 个应用由用户按需下载）

### ArtCraft Launcher —— 未修改、可撤销

| 项 | 内容 |
| --- | --- |
| 包名 / 版本 | `artcraft-launcher` 0.20.3-1（deb 18,718,958 字节，sha256 `9eff43c8b2fb02d32ae6c64ac5cd49748df5d55c97b78f850bbefce685b186ed`） |
| license | **Apache-2.0 + MIT 双许可**（deb 内 `usr/share/doc/artcraft-launcher/LICENSE-APACHE`、`LICENSE-MIT`） |
| 出处 URL | https://github.com/storytold/craft-launcher （release `v0.20.3` 的 `artcraft-launcher-0.20.3-linux-x86_64.deb`） |
| 用它的哪个能力 | 应用商店：按需下载 AniCraft / CADCraft / WordCraft 等 17 个应用 |
| **未修改** | 官方 deb 原样安装，**未打补丁、未改配置、未改二进制**；`/usr/share/applications/ai.storyteller.artcraft-launcher.desktop` 也是包内原件 |
| **可撤销** | 不是构建依赖，`apt-get remove artcraft-launcher` 即可移除；移除后办公组三个占位变成「未安装」，系统其余功能不受影响 |
| 许可原文 | `docs/licenses/artcraft-launcher.LICENSE-APACHE.txt`、`docs/licenses/artcraft-launcher.LICENSE-MIT.txt` |

## 6. 复核方法（任何人可重跑）

```bash
# ① 版本：直接从镜像的 rootfs 缓存层读 dpkg status，不用起 VM
tar -xOf /srv/ai-host-os/cache/rootfs-noble-provisioned-v13.tar ./var/lib/dpkg/status > /tmp/status.txt
awk '/^Package: pcmanfm$/{f=1} f&&/^Version:/{print;exit}' /tmp/status.txt

# ② license：从 noble 源包取 Debian copyright 原文（本仓库 docs/licenses/ 就是这么来的）
apt-get download pcmanfm && dpkg-deb -x pcmanfm_*.deb /tmp/x && \
  grep -m1 '^License:' /tmp/x/usr/share/doc/pcmanfm/copyright
```

**例外（台账里已标注）**：`ouch` 是上游静态二进制，不是 dpkg 包，`dpkg status` 里查不到它——
版本用镜像内 `ouch --version` 复核（0.8.3），许可原文是上游 `LICENSE`（MIT），存 `docs/licenses/ouch.LICENSE.txt`。
`mesa-vulkan-drivers` / `libvulkan1` / libav* 的许可原文体积大未入库，台账给了上游文件位置（`COPYING` / `LICENSE.txt` / `legal.html`）。
