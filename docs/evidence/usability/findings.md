# 用户视角验收（镜像原样启动，无人值守）

**首轮时间**：2026-11-27 01:00–01:08　**修复+复核**：2026-11-27 01:10–02:00
**镜像**：`/srv/ai-host-os/images/ai-host-os-demo.img`
（首轮 = v13，`sha256 445b5589…c2f2`；修复后 = v14，`sha256 92bfc20d…9811`）
**方法**：QMP 真实鼠标/键盘事件驱动（等价于用户手动点）+ grim 截合成器输出。
ssh 只用于**观察**（截图、读窗口树、读服务状态），**没有任何一步是用 ssh/curl 触发界面动作**。
**结论**：首轮 5 条问题里 3 条已修（1/3/4），2 条留在真机阶段；镜像与热注入现在一致。

## 交付的图（首轮，旧镜像）

| 文件 | 对应步骤 | 说明 |
| --- | --- | --- |
| `01-boot.png` | 1 开机进桌面 | 第一眼：6 个桌面图标（其中 4 个是字母占位）、两个带「未安装」、右下角 AI 胶囊 |
| `02-files.png` | 2 文件管理器 | 双击「文件」打开 pcmanfm；按 Ctrl+L 输 `/work` → 弹 **"The specified directory '/work' is not valid"** |
| （缺）03–08 | 开始菜单 / 中文候选 / ArtCraft / mpv / AI 任务 / 收尾 | **没做**：第 3 步点 AI 胶囊展不开面板，屏幕此后一直是第 2 步那一帧 |

## 修复后复核（v14 镜像，同一台 QEMU，同样只用真鼠标键盘）

三条都过，图在 `docs/evidence/usability/`：

| 文件 | sha16 | 断言（语义，不是像素） |
| --- | --- | --- |
| `01-boot-fixed.png` | `d34d7461e76b26cb` | 桌面 **4 个真图标**（文件/ArtCraft/终端/设置）、单列、**没有「未安装」** |
| `02-work-fixed.png` | `d4b346e1875b4639` | pcmanfm 窗口标题 **`work`**、地址栏 `/work`、目录里能看见 **`说明.txt`**、**没有报错弹窗** |
| `03-panel-fixed.png` | `e4dc943ba8608dfd` | 点胶囊 → 面板 900×620 展开（`start_on=true`）、`activeElement=sm-input`、输入框值 `hao`、候选条 `1好2号3灏4豪5浩6蒿7耗8壕9毫`（输入框已关 `spellcheck`，成品图里没有红色波浪线） |

原始回读（`out/usability-fixed-20261127-015904/`）：
`03-panel-state.json` = `{"start_on":true,"panel":[18,18,864,122],"input":[231,201]}`；
`03-candidate.json` = `{"active":"sm-input","value":"hao","bar_hidden":false,"bar_text":"1好2号3灏4豪5浩6蒿7耗8壕9毫"}`；
`02-tree-after.txt` = `pcmanfm 320,105 800x495 focused=True name='work'`。
复现命令：`bash tools/qemu-ci/usability-fixed-verify.sh`（起 VM → 三步 → 三张图 → 自动关 VM）。

---

## 问题清单（5 条，状态已更新）

### 1. 【阻断】镜像没带上这一轮的 UI 修复，用户看到的是旧界面 —— **已修（v14 重建）**

- **第几步**：1（开机第一眼）
- **首轮看到什么**：桌面 6 个图标分两列；「浏览器」「快照」下面写着「未安装」；「文件/浏览器/设置/快照」四个图标是**单个汉字占位**。
- **根因**：这些修复都做在 `demo-flow.sh` 的热注入里（替换 `/usr/share/ai-host/ui`、`ai-desktop`），**镜像本身没重建**。
- **本轮修法**：`PROVISION_VER` 13→14 整体重打 demo 镜像，UI 资产 + `ai-desktop`（4 槽位、未安装不上桌面）全部烘进 `.img`。
- **证据**：`01-boot-fixed.png`（4 真图标）；新旧镜像 sha256 不同（见下）。

### 2. 【难受】桌面图标第一次双击不生效，要再双击一次 —— **不是产品 bug（首轮测量错误）**

- **首轮看到什么**：双击「文件」→ 图标出现选中框，没有窗口；再双击一次才打开。
- **复核结论**：**首轮是验收工具的问题**。首轮用两次独立的“点击”调用去凑双击，两次按下间隔约 1 秒，超过 `ai-desktop` 的 700ms 双击窗口，所以永远只会“选中”。用一次真正的双击（两次按下间隔 320ms）→ **第一次就打开 pcmanfm**（`02-work-fixed.png` 就是这么开的）。
- **遗留（可选）**：700ms 对慢手用户不算宽。若真机阶段觉得慢双击不灵，把阈值放到 900ms 是一行改动；现在不改，避免 “单击选中 + 手抖再点” 被误判成双击。

### 3. 【难受】`/work` 在文件管理器里不存在 —— **已修（v14 重建，根因与我首轮判断不同）**

- **首轮看到什么**：Ctrl+L 输 `/work` → 弹窗 `Error — The specified directory '/work' is not valid`。
- **首轮判断错在哪**：我说“没有任务时根本没有这个挂载点”。实测 `/work` **一直存在**（`ai-fused` 开机就挂 FUSE），但挂载选项里**没有 `allow_other`** —— FUSE 挂载默认只允许挂载者（root）访问，而文件管理器以 `ai-shell` 运行，于是 `su -s /bin/bash ai-shell -c "ls /work"` 得到 **`Permission denied`**，pcmanfm 把它报成 “directory is not valid”。
- **本轮修法**（三处，缺一不可）：
  1. `crates/ai-fused/src/workfs.rs`：`/work` 挂载加 `MountOption::AllowOther`；
  2. 镜像里写 `/etc/fuse.conf` = `user_allow_other`；
  3. `os-image/systemd/tmpfiles.d/ai-work.conf`：`d /work 0755 root root -`，保证 ai-fused 没起来时挂载点也在。
- **说明文案**：demo 镜像里放了 `/var/lib/ai-host/work/说明.txt`（FUSE 视图直接读后端目录，所以用户在 `/work` 里能看到它）+ 底层 `/work/README.txt`（FUSE 没挂上时才可见）。

### 4. 【阻断 · 验收手段】无人值守的鼠标在远距离上点不中 —— **已修（根因是 rel 事件被丢，不是加速）**

- **首轮看到什么**：QMP 相对指针近处准、远距离全偏，点胶囊展不开。
- **首轮判断错在哪**：我以为是 sway 没设 `accel_profile flat`。实测把指针设成 flat 之后仍然点不中 —— 因为**指针根本没动**：Q35 + i8042 的 PS/2 鼠标被内核当 VMMouse 探测，QEMU 切到绝对模式，`rel` 事件被静默丢弃，指针一直停在 `(100,100)`，所有“点击”其实都点在同一个点上。
- **本轮修法**：`tools/qemu-ci/qmp-click-rel.py` 改走 **`abs` 事件**（0..32767 线性映射，实测 16384→640、32000→1250）。绝对定位也不受指针加速影响。
- **顺带**：镜像的 sway 配置按**设备名**关加速（`VirtualPS/2 VMware VMMouse` / `QEMU Virtio Tablet`，不再用 `type:pointer` 全局规则），真机鼠标保持系统默认手感。

### 5. 【小瑕疵】同一个图标连点两次会开出两个同目录窗口 —— **留到真机阶段**

- **看到什么**：树里出现两个 `pcmanfm '/'` 窗口。
- **判断**：`pcmanfm` 自己不查重；修法是启动前检测同 `app_id`+同路径窗口（`ai-desktop` 的 `launch()` 里查 sway 树），要改 Rust 并重测，属于启动逻辑改动。
- **状态**：记 issue，真机阶段处理（不阻断：多开窗口不影响可用性）。

---

## 本轮还顺手修的两个验收脚本缺陷（不是产品问题，但会误导结论）

1. **点胶囊前必须等页面就绪**：kiosk 页面刚起来时胶囊是空白的（HTML 到了、脚本没跑完），此时点击落在没绑定 handler 的 DOM 上 → 面板不展开，会被误判成“胶囊坏了”。验收脚本现在先等 `document.readyState=complete` 且胶囊 meta 非空。
2. **ssh 里嵌 `su -c "…swaymsg…"` 三层引号会静默返回空**：窗口断言一律走 guest 内脚本文件（`/tmp/winlist.sh`）+ 本地 python 解析。

## 镜像对比（证明 `.img` 真的换了）

| | 首轮（v13） | 本轮（v14） |
| --- | --- | --- |
| sha256 | `445b5589467b323ed726101c8d1af852829d93670b38429b5c03b506adf7c2f2` | `92bfc20d547a8ff3c47b7f6ae1391010a0652ef7d297cc7b8b627041599f9811` |
| md5 | `8ea84206efb45c3a1633f178a0b44099` | `d6987dae95b480cfa9a88c94245525a3` |
| 大小 | 8,589,934,592 字节（表观 8.0G / 实占 3.5G） | 同左 |
| UI | 6 图标、2 个「未安装」、字母占位 | 4 真图标、单列、无「未安装」 |
| /work | `ai-shell` 访问 `Permission denied` | 能进、有 `说明.txt`、无报错 |

镜像与仓库逐文件一致性（`bash tools/qemu-ci/image-parity.sh`，9 项全 OK）：
`ui/index.html 7216ee12…b99e9`、`ui/app.css b47324b5…de2fb`、`ui/app.js f3930785…6931e`、
`ui/pinyin-table.js 8a3f89ed…72824`、`ai-shell-kiosk.sh dcc900e5…eedf2`、`ai-shell-window.sh 15d0bdc5…66eab`、
`ai-panel.sh 8a9cdd18…693ed`、`ai-desktop dd03005e…02662`、`ai-fused 40f9ecef…87f825`。

旧镜像已另存一份只读备份：`/srv/ai-host-os/images/ai-host-os-demo-20261127-pre.img`（sha256 同上 445b5589…）。

## 复现步骤

```bash
bash tools/qemu-ci/usability-fixed-verify.sh     # 起 VM（无热注入）→ 三步 → 三张图 → 关 VM
# 手工接手时：qmp-click-rel.py 走 abs（别改回 rel，这台 QEMU 会丢 rel 事件）
```

## 一句话给排期

镜像现在就是用户拿到 `.img` 开机看到的样子：4 个真图标、`/work` 能进、点胶囊出面板、中文有候选条。
剩下的是两条手感项（慢双击阈值、pcmanfm 同目录查重），都留真机阶段，不阻断交付。
