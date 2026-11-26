# 第三方组件与许可声明（THIRD-PARTY NOTICES）

本系统随附以下第三方组件。分发本系统（镜像/U 盘/镜像文件）时须同时保留本文件。

## OPPO Sans 4.0

**本系统使用了 OPPO Sans 字体，版权归 Guangdong OPPO Mobile Telecommunications Corp., Ltd. 所有。**

- 来源：<https://coloros-website-cn.allawnfs.com/font/OPPO_Sans_4.0.zip>
  （下载需 `Referer: https://www.coloros.com/article/A00000074/`）
- 文件：`os-image/fonts/oppo-sans/OPPO Sans 4.0.ttf`（22,741,096 字节，
  sha256 `6c7d5864c661516e1f400d9f21e4297f2e2a0719909691e29607cc4ef484a9f4`）
- **未做任何修改**：不做子集化、不改字形、不改元数据（许可证第 2 条第 2 款禁止修改）。
- 许可证：OPPO Sans Fonts License Agreement（可撤销），全文见
  `os-image/fonts/oppo-sans/OPPO Sans 4.0 License Notice.txt`，并随镜像安装到
  `/usr/share/fonts/opentype/oppo-sans/`。
- 许可用途：随软件免费商用、嵌入、捆绑、再分发；**不允许单独分发或售卖字体**；
  必须显著声明使用了 OPPO Sans（本文件即是）。
- 风险：该许可证为 **revocable**。因此系统同时保留 Noto Sans CJK SC 子集作为回退
  （见下），不把 OPPO Sans 作为唯一字体依赖。

## Noto Sans CJK SC（子集）

- 来源：Ubuntu `fonts-noto-cjk`（Noto Sans CJK），许可证 **SIL Open Font License 1.1**（OFL-1.1，允许子集化）。
- 文件：`os-image/fonts/NotoSansSC-Regular-subset.otf`（3.1MB，GB2312 汉字 6763 + ASCII + 常用标点，共 7543 字符）
- 用途：OPPO Sans 的回退字体；若 OPPO 许可被撤销，本子集可独立支撑中文显示。

## 其他随镜像分发的第三方组件

| 组件 | 许可证 | 位置 |
| --- | --- | --- |
| Linux kernel | GPL-2.0 | 镜像内核 |
| systemd | LGPL-2.1 | 镜像 |
| GRUB | GPL-3.0 | 镜像 |
| Chromium（浏览器池） | BSD-3-Clause + 第三方 | `/opt/chromium` |
| dsh（DeepSeek Harness） | 见其 npm 包许可 | `/opt/dsh` |
| fcitx5（可选 IME 包） | LGPL-2.1 | 仅独立安装包，不静态链接 |
| Tailscale（若启用） | BSD-3-Clause | 独立包 |
| Noto Sans CJK（子集） | OFL-1.1 | `os-image/fonts/` |
| OPPO Sans 4.0 | OPPO Sans Fonts License（可撤销） | `os-image/fonts/oppo-sans/` |
