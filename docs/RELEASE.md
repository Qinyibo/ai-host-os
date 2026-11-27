# 发布清单（RELEASE）

> 这一版是 **v0.1.0（Phase 2 可运行里程碑）**：能开机进真桌面、能一条命令跑完六幕、能被人接手、能对外接入（REST + MCP）。
> 系统级中文输入已打通（Q3b 已解决）。办公套件按需下载 —— 这是已知限制，不是缺陷说明。
> **本清单 2026-11-26 22:55 逐条实跑过一遍，勾选行都附了实测值。**
> **2026-11-27 02:00 更新**：按用户视角走查的结论重建镜像（`PROVISION_VER=14`）——UI 资产 / `ai-desktop` /
> `/work`（含 `allow_other` 与说明文件）/ 虚拟指针配置全部烘进 `.img`；六幕证据也换成**镜像原样跑出来的**
> （`demo-flow.sh` 现在会先比对镜像与仓库的 sha256，一致就跳过热注入）。镜像 sha256 见下。

## 1. 产物

| 产物 | 路径 | 大小 | 校验 |
| --- | --- | --- | --- |
| demo 镜像 | `/srv/ai-host-os/images/ai-host-os-demo.img` | 8.0GB 表观 / 3.5GB 实占 | sha256 见下 |
| 六幕证据 | `docs/evidence/demo-flow/*.png` + `demo-flow.json` | 6 张，共 ~410KB | 每张 sha16 见 `docs/RUN-REPORT.md` |
| 许可证台账 | `docs/LICENSES.md` + `docs/licenses/`（14 份原文） | — | 逐条可复核 |
| 第三方声明 | `docs/THIRD-PARTY.md` | — | OPPO Sans / ArtCraft 必须显著声明 |
| 一键 demo | `tools/qemu-ci/demo-flow.sh` | — | 自带前置自检，缺什么报什么；干净状态实测 **333 秒 / exit 0**（镜像原样，跳过热注入） |
| 远程 MCP 验收 | `docs/specs/REMOTE.md` + `docs/evidence/remote/mcp-screenshot-external.png` | — | **外部客户端实测**（Windows 侧独立 curl），截屏 sha16 `3b09a8d31dafa7bb` |

镜像 sha256：

```text
92bfc20d547a8ff3c47b7f6ae1391010a0652ef7d297cc7b8b627041599f9811  ai-host-os-demo.img
（8,589,934,592 字节；2026-11-27 01:53 构建，PROVISION_VER=14；md5 d6987dae95b480cfa9a88c94245525a3）
（2026-11-27 09:32 用同一份仓库内容重建：f78ddb9d0acf3e8a…3234
  —— `image-parity.sh` 逐文件 9 项 sha256 全 OK，差异只在构建时间戳；六幕证据仍来自 92bfc20d 那一版）
（上一版 445b5589467b323ed726101c8d1af852829d93670b38429b5c03b506adf7c2f2 只做了备份，
  /srv/ai-host-os/images/ai-host-os-demo-20261127-pre.img —— 那一版开机看到的是旧界面）
```

**镜像 = 仓库**（`bash tools/qemu-ci/image-parity.sh`，离线只读挂载逐文件比对，9 项全 OK）：

```text
ui/index.html          7216ee12b63bfad2c1a9346cc1366e773ee000cdf7a72881a15ece91f39b99e9
ui/app.css             b47324b577eb7f22f2f23f07393c93fad67713fce6cccfe38c6f983c8b5de2fb
ui/app.js              f39307855681ab3fd677d125dfa7271faf72934cbded1e2d7bf18c163dd6931e
ui/pinyin-table.js     8a3f89edf8523215c15785da0d6bb9e7fb8af970d0a8015942ec76fab7ed2824
ai-shell-kiosk.sh      dcc900e59863f26c755698132ab5fc470fb45af9ae8715f2c92aa2e0e31eedf2
ai-shell-window.sh     15d0bdc50892d5a7044a3b539fa4481d043a972459b53e5effb440d5ba566eab
ai-panel.sh            8a9cdd1838e55dc153421001e5ecb11e897ab313972d9b757681a0b81e2693ed
ai-desktop             dd03005ef34d0de9f009df4c2a3eceae85a9304840ea486ea98bb6bacdf02662
ai-fused               40f9ecef62b5f4fe21627884e5d88e5b92175558253f2e323684b289ea87f825
```

## 2. 分发时必须带的东西（合规硬要求）

镜像构建时裁掉了 `/usr/share/doc`（省约 40MB），所以二进制里没有各包的版权声明，义务落在仓库这两处：

1. `docs/LICENSES.md`（逐条：包名 / 版本 / license / 出处 URL / 用它的哪个能力 / 原文路径）
2. `docs/licenses/`（Debian `copyright` 原文 + ArtCraft 的 Apache-2.0/MIT + ouch 的 MIT）

另外必须显著声明：**本系统使用了 OPPO Sans 字体**（版权归 OPPO 所有，许可证可撤销，未做修改）。
把镜像文件 / U 盘交给别人时，把 `docs/` 一起给，别只给 `.img`。

## 3. 验收清单（发包前逐条勾；`[x]` 的行为 2026-11-26 22:55 实测）

- [x] `bash tools/qemu-ci/demo-flow.sh` → **exit 0**，日志里六幕语义断言全过 —— **镜像原样跑（跳过热注入：镜像与仓库 sha256 一致）**，干净状态 **333 秒**，run `demo-20261127-082243`
- [x] `docs/evidence/demo-flow/` 六张图与 `out/demo-20261127-082243/` 的 sha16 一致（**镜像真实产物**，不是热注入的）—— 六张逐一比对全 `OK`（`57a54ad9f8a7c320` / `7d148a3927791ebd` / `9c1ef0ae5c29cea8` / `ba7bdc33235f088a` / `cf6b1228e2c42a99` / `f8dbd3cb14bfed8a`）
- [x] `docs/evidence/demo-flow.json` 里 `non_app_windows=0`、`app_windows=3`、`no_sandbox_flags=0`
- [x] `python3 schemas/validate.py --selftest` 通过 —— **42 通过 / 0 失败**
- [x] `docs/LICENSES.md` 里每个包都能用文末命令复核出版本号 —— 抽查 mpv `0.37.0-1ubuntu4`、mesa `24.0.5-1ubuntu1`、fcitx5 `5.1.7-1build3`、sway `1.9-1build2`、foot `1.16.2-2build1`、artcraft-launcher `0.20.3-1` 全部与台账一致（`ouch` 例外：上游静态二进制，不在 dpkg status，用 `ouch --version` 复核）
- [x] `docs/THIRD-PARTY.md` 的 OPPO Sans 声明在 —— 文件内 7 处提及；字体本体 sha256 `6c7d5864…a9f4` 与台账一致，许可原文 `os-image/fonts/oppo-sans/OPPO Sans 4.0 License Notice.txt` 在
- [x] 镜像 sha256 与记录一致 —— `92bfc20d547a8ff3c47b7f6ae1391010a0652ef7d297cc7b8b627041599f9811`，8,589,934,592 字节（v14，2026-11-27 01:53）
- [x] 镜像与仓库逐文件一致（`bash tools/qemu-ci/image-parity.sh`）—— 9 项 sha256 全 OK，见 §1
- [x] 镜像与热注入一致（用户视角三点复核，`tools/qemu-ci/usability-fixed-verify.sh`）—— 4 真图标 / `/work` 能进有说明 / 点胶囊出面板 + 拼音候选条；三张图 `01-boot-fixed` `d34d7461e76b26cb`、`02-work-fixed` `d4b346e1875b4639`、`03-panel-fixed` `e4dc943ba8608dfd`
- [x] 远程 MCP 由**外部客户端**实测通过（`initialize` / `tools/list` 8 个工具 / `exec` / `logs` / `screenshot`），见 `docs/specs/REMOTE.md` 第 4 节

## 4. Release 说明（可直接贴）

**极简 AI 主机 OS v0.1.0 —— 一台能自己动手、人随时接管的 4GB AI 工作站**

- 真桌面：壁纸 + 4 个桌面图标（`ai-desktop` 画在 layer-shell 背景层，只画装好的应用），应用窗口默认浮动，壁纸始终看得见。
- AI 常驻入口：右下角 420×64 胶囊，展开成 900×620 面板；**都是真窗口**，由 sway IPC 改几何，不是网页全屏。
- AI 做事 + 人接管：任务卡 8 种状态，`等你确认` / `你在操作` / `交还 AI 继续` 都在真实 DOM 里断言过。
- 结果随时可见：任务还在 running 时，结果文件就已经显示在「项目资料」里（不是等 done 才显示）。
- 对外接入：`/api/v1/{state,exec,screenshot,logs,apps,tasks,tokens,pair}` + MCP Streamable HTTP `/mcp`（8 个工具），
  配对码换长期 token、多客户端、可撤销；屏幕上直接给一行可复制的 MCP 地址 + 二维码。
- 底座：8GB 根盘、nftables 默认 drop（只放行 LAN 的 22/8080）、lavapipe 软件 Vulkan、zram。
- 实测：空闲 `used 592MB`、四应用同开 `used 693MB`、冷启动 `2.260s`（run `20261125T201213`）、镜像 3.5GB 实占。
- 已知限制：QEMU 里没有绝对定位指针（真机正常）；办公套件按需下载；中文输入已打通但候选面板还没上屏、面板输入框有焦点 bug（两小项，见 `docs/OPEN-QUESTIONS.md` Q3b）。

许可证：Apache-2.0（L0 内核与驱动沿用上游 GPLv2）。第三方组件与字体许可见 `docs/THIRD-PARTY.md`、`docs/LICENSES.md`。

## 5. 校验值

```bash
# 复核镜像
sha256sum /srv/ai-host-os/images/ai-host-os-demo.img
# 复核任一个包的版本（不用起 VM）
tar -xOf /srv/ai-host-os/cache/rootfs-noble-provisioned-v13.tar ./var/lib/dpkg/status > /tmp/s.txt
awk '/^Package: mpv$/{f=1} f&&/^Version:/{print;exit}' /tmp/s.txt
```
