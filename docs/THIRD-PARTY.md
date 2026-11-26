# 第三方组件与许可声明（THIRD-PARTY NOTICES）

本系统随附以下第三方组件。**分发本系统（镜像 / U 盘 / 镜像文件）时必须同时附带
[`docs/LICENSES.md`](LICENSES.md) 与 `docs/licenses/` 目录**（逐条台账 + 许可原文）。

> 为什么必须附带：镜像构建时裁掉了 `/usr/share/doc`（约 40MB，见 `tools/qemu-ci/build-image.sh`），
> 二进制里不再有各包的版权声明，所以合规义务落在本仓库的这两个路径上。少了它们就是不合规分发。

## OPPO Sans 4.0（必须显著声明）

**本系统使用了 OPPO Sans 字体，版权归 Guangdong OPPO Mobile Telecommunications Corp., Ltd. 所有。**

- 版本 / 文件：OPPO Sans 4.0，`os-image/fonts/oppo-sans/OPPO Sans 4.0.ttf`
  （22,741,096 字节，sha256 `6c7d5864c661516e1f400d9f21e4297f2e2a0719909691e29607cc4ef484a9f4`）
- 出处：<https://coloros-website-cn.allawnfs.com/font/OPPO_Sans_4.0.zip>
  （下载需 `Referer: https://www.coloros.com/article/A00000074/`）
- license：**OPPO Sans Fonts License Agreement（revocable / 可撤销）**
- **未做任何修改**：不子集化、不改字形、不改元数据（许可证第 2 条第 2 款禁止修改）。
- 许可用途：随软件免费商用、嵌入、捆绑、再分发；**不允许单独分发或售卖字体**。
- 许可原文：`os-image/fonts/oppo-sans/OPPO Sans 4.0 License Notice.txt`
  （并随镜像安装到 `/usr/share/fonts/opentype/oppo-sans/`）
- 风险与应对：该许可证 **可撤销**。系统同时保留 Noto Sans CJK SC 子集（OFL-1.1）作为回退，
  不把 OPPO Sans 作为唯一字体依赖；撤销时替换字体文件重新打包即可，不影响其他功能。

## ArtCraft Launcher 0.20.3（应用商店，只装启动器）

- 包：`artcraft-launcher` 0.20.3-1（deb 18,718,958 字节，
  sha256 `9eff43c8b2fb02d32ae6c64ac5cd49748df5d55c97b78f850bbefce685b186ed`）
- 出处：<https://github.com/storytold/craft-launcher>（release `v0.20.3`，
  `artcraft-launcher-0.20.3-linux-x86_64.deb`）
- license：**Apache-2.0 + MIT 双许可**（原文 `docs/licenses/artcraft-launcher.LICENSE-APACHE.txt`、
  `docs/licenses/artcraft-launcher.LICENSE-MIT.txt`）
- **未做修改**：官方 deb 原样安装，未打补丁、未改配置、未改二进制。
- **可撤销**：`apt-get remove artcraft-launcher` 即移除；它不是任何系统功能的构建依赖，
  移除后办公组三个占位显示「未安装」，其余功能不受影响。
- 只装启动器：17 个应用（AniCraft / CADCraft / WordCraft 等）由用户按需下载，不随镜像分发。

## Noto Sans CJK SC（子集，回退字体）

- 文件：`os-image/fonts/NotoSansSC-Regular-subset.otf`（3.1MB，GB2312 汉字 6763 + ASCII + 常用标点，共 7543 字符）
- license：**SIL Open Font License 1.1**（OFL-1.1，允许子集化）
- 出处：<https://github.com/notofonts/noto-cjk>（Ubuntu `fonts-noto-cjk`）
- 用途：OPPO Sans 的回退；OPPO 许可被撤销时中文仍能显示。

## 其余随镜像分发的组件（逐条版本与许可原文见 docs/LICENSES.md）

| 组件 | 版本 | license | 用途 |
| --- | --- | --- | --- |
| Linux kernel | 6.8.0-31.31 | GPL-2.0 | 内核 |
| systemd | 255.4-1ubuntu8 | LGPL-2.1+ | init / units / zram |
| sway | 1.9-1build2 | Expat | 桌面会话合成器 |
| seatd | 0.8.0-1 | Expat | DRM 会话权限 |
| foot / pcmanfm / mpv / imv / xarchiver | 1.16.2 / 1.3.2 / 0.37.0 / 4.4.0 / 0.5.4.22 | Expat / GPL-2+ / LGPL-2.1+ / Expat / GPL-2+ | 终端 / 文件 / 视频 / 图片 / 压缩 |
| ffmpeg 库（libav*） | 7:6.1.1-3ubuntu5 | LGPL-2.1+ | mpv 解码后端 |
| nftables | 1.0.9-1build1 | GPL-2 | 防火墙 |
| mesa-vulkan-drivers（lavapipe） | 24.0.5-1ubuntu1 | MIT + 第三方 | 软件 Vulkan |
| libvulkan1 | 1.3.275.0-1build1 | Apache-2.0 | Vulkan loader |
| grim | 1.4.0+ds-2build2 | Expat | 截图 |
| jq | 1.7.1-3build1 | MIT | 脚本解析 JSON |
| python3-qrcode | 7.4.2-4 | BSD-3-clause | 屏幕二维码 |
| ouch | 0.8.3 | MIT | 压缩 CLI |
| Chromium（Playwright build 1148） | 131.0.6778.33 | BSD-3-Clause + 第三方 | 浏览器池 / 桌面 shell |
| nodejs | 18.19.1+dfsg-6ubuntu5 | MIT + 第三方 | 服务侧运行时 |
| fcitx5 / fcitx5-chinese-addons | 5.1.7 / 5.1.3 | LGPL-2.1+ | 中文输入法（未接通，见 OPEN-QUESTIONS Q3b） |
| dsh（DeepSeek Harness） | 见 npm 包 | 见其 npm 包许可 | AI 大脑 |
| Tailscale（可选启用） | — | BSD-3-Clause | 远程组网 |
