# 远程控制台 v1（零安装：浏览器打开就用）

**日期**：2026-11-26　**状态**：可用（第一版三块：状态 / 命令 / 桌面截图）

## 怎么用

1. 屏幕待机看板中央大字显示 `http://<本机IP>:8080` 与 **6 位配对码**（系统栏右侧也常驻显示地址）。
2. 手机/电脑浏览器打开该地址 → 输入屏幕上的配对码 → 直接用。
3. 配对码 **5 分钟**自动换新；连续输错 **5 次锁 5 分钟**。

## 组成（不新增常驻进程）

| 文件 | 作用 |
|---|---|
| `os-image/systemd/units/ai-remote.socket` | 监听 `0.0.0.0:8080`，socket 激活 |
| `os-image/systemd/units/ai-remote.service` | 被唤醒后跑 `ai-remote.py`，空闲 90 秒自杀 |
| `os-image/lib/ai-remote.py` | 页面 + `/api/status` `/api/cmd` `/api/shot`，配对码校验 |
| `crates/ai-fused` 的 `/api/pair` | 生成/轮换配对码（`/run/ai-host/pair.json`，0600），给桌面显示 IP+码 |

## 实测证据（`/srv/ai-host-os/run/remote/`，脚本 `tools/qemu-ci/remote-verify.sh`）

**① 鉴权**
```
no_code_http=401
```
**② 正确配对码 → 状态（原始返回）**
```
{"ok": true, "ip": "10.0.2.15", "mem_total_mb": 3910, "mem_avail_mb": 3335,
 "load": [0.54, 0.27, 0.1], "uptime_s": 92, "services": "active active"}
```
**③ 命令执行（POST /api/cmd，原始回显）**
```
{"rc": 0, "out": " 16:09:44 up 1 min,  2 users,  load average: 0.54, 0.27, 0.10\n"}
{"rc": 0, "out": "               total        used        free      shared  buff/cache   available\n
Mem:            3910         572        2772          43         819        3337\n
Swap:           3909           0        3909\n"}
```
**④ 空闲零常驻进程（socket 激活的核心承诺）**
```
$ systemctl is-active ai-remote.service   → inactive
$ systemctl is-active ai-remote.socket    → active
$ ps -eo args | grep -c "[a]i-remote.py"  → 0
```
**⑤ 宿主机（Windows 侧）浏览器真实打开**：`docs/evidence/remote/console.png`（Windows 上 Chrome headless 通过 `127.0.0.1:8088 → guest:8080` 转发打开，页面显示 IP/内存/负载/服务 + 命令框 + 截图按钮）；屏幕上看板与配对码：`docs/evidence/remote/board.png`。

## 已知边界（未做 / 明确推后）

1. **nftables 默认丢包没落**：demo 镜像里没有 `nft`（`command -v nft` → no-nft）。当前防护是「只监听 + 配对码 + 失败锁定」；要上默认丢弃需要镜像装 `nftables` 并把上面三条规则写进 unit（局域网放行 8080/22）。
2. 只能局域网访问：QEMU user-mode NAT 下宿主要做 `hostfwd`（本轮用 `127.0.0.1:8088 → guest:8080` 验证）。真机直接用网卡 IP。
3. 桌面截图依赖 `grim` + `WAYLAND_DISPLAY=wayland-1`（与 demo/看板同一路径）。
4. 还没做：TLS（局域网内明文）、多用户、审计落盘。第二三步（桌面截图已有、SSH 一键免密）下一轮。
