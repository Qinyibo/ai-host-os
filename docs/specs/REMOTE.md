# 远程控制台：v1（浏览器网页）→ v2（AI 接入优先：REST + MCP）

**日期**：2026-11-26　**状态**：v2 可用，**已由外部客户端实测验收**

> 设计原则：**对外只有一套 API**——REST `/api/v1/*` + MCP `POST /mcp`；人用的网页只是这套 API 的一个前端。
> 实现在 `os-image/lib/ai-remote.py`（由 `ai-remote.socket` 拉起，监听 `0.0.0.0:8080`，空闲 90 秒自动退出）。

## 1. 认证：两层，别混

| 层 | 是什么 | 存放 | 用途 |
| --- | --- | --- | --- |
| 配对码 | 6 位数字，5 分钟有效，连续失败 5 次锁 5 分钟 | `/run/ai-host/pair.json`（**按需生成**：ai-fused 的 `/api/pair` 被调用时才写） | 只用来**换长期 token** |
| 长期 API token | `ai_…` | `/var/lib/ai-host/remote/tokens.json`，**只存 sha256**，0600 | 所有 `/api/v1/*` 与 `/mcp` 都认；可多客户端（各带 label）、可撤销 |

配对码取法（guest 内，要 `X-Ai-Token`，即本机屏幕用的那个 token）：

```bash
P=$(cat /run/ai-host/ui.port); T=$(cat /run/ai-host/ui.token)
curl -s -H "X-Ai-Token: $T" "http://127.0.0.1:$P/api/pair"        # → {"code":"710724","expires":...}
curl -s -X POST http://<host>:8080/api/v1/pair -H 'Content-Type: application/json' \
     -d '{"code":"710724","label":"my-client"}'                    # → {"token":"ai_…"}
```

## 2. 端点（v2）

| 方法 / 路径 | 作用 |
| --- | --- |
| `GET /api/v1/state` | 主机实时状态：IP、内存、负载、磁盘、服务、MCP 地址 |
| `POST /api/v1/exec {cmd,timeout_s}` | root shell 执行一条命令 → `{ok,rc,out,duration_ms}`（上限 120s） |
| `GET /api/v1/screenshot` | 当前桌面 PNG（原图 1280×800） |
| `GET /api/v1/logs?unit=&lines=` | journald 行（上限 500 行） |
| `GET /api/v1/apps` / `POST /api/v1/apps {id}` | 列出 / 启动应用 |
| `POST /api/v1/tasks {prompt,kind}` / `GET /api/v1/tasks` | 建任务 / 列任务 |
| `POST /api/v1/pair` | 配对码换长期 token |
| `GET /api/openapi.json` | OpenAPI 3.1 schema |
| `POST /mcp` | MCP Streamable HTTP（无状态、一问一答，不走 SSE；只实现 tools） |

错误统一：`{"error": {"code": "...", "message": "..."}}`。

MCP 的 8 个工具：`state` / `exec` / `logs` / `apps_list` / `apps_launch` / `task_new` / `tasks_list` / `screenshot`
——任何支持 MCP 的客户端填 URL + `Authorization: Bearer ai_…` 即可；`screenshot` 返回 `image/png` 内容块（base64）。

## 3. 起一台「外部可连」的机器（验收用）

```bash
bash tools/qemu-ci/mcp-serve.sh        # 起 VM + 触发配对码 + 换 token + 自检，一条命令
```

- QEMU 加 `hostfwd=tcp:127.0.0.1:8088-:8080`（**8080 不直接暴露**，只经这条转发）；
- 接入信息写到 `/srv/ai-host-os/run/mcp-token.txt`（0600）：`MCP_URL` / `TOKEN` / `AUTH_HEADER` / `PAIR_CODE` / `STOP`；
- VM 起好后**不自动关**（脚本不设 trap）；停止：`bash -c 'kill $(cat /srv/ai-host-os/run/mcp-serve/qemu.pid)'`；
- 自检产物：`/srv/ai-host-os/run/mcp-serve-<时间戳>/`（`02-tools.json`、`03-exec.json`、`04-screen.png`）。

Windows 侧可达性实测：QEMU 绑在 WSL 的 `127.0.0.1:8088`，经 WSL2 localhost 转发，Windows 上
`http://127.0.0.1:8088/...` 直接可用（另备 `MCP_URL_ALT` = WSL IP，转发不通时用它）。

## 4. 外部客户端实测（**由外部客户端实测，非自检**）

验收人：用户（Windows 11 侧，独立 curl 客户端，不经 WSL、不跑本仓脚本）。
目标：`http://127.0.0.1:8088`（QEMU hostfwd → guest:8080）。原始回显：

| 调用 | 原始结果 |
| --- | --- |
| `initialize` | `{"protocolVersion":"2025-06-18","capabilities":{"tools":...},"serverInfo":{"name":"ai-host-os","version":"2.0.0"}}` |
| `tools/list` | 8 个工具全在：`state` `exec` `logs` `apps_list` `apps_launch` `task_new` `tasks_list` `screenshot` |
| `tools/call exec` | `rc=0`，真实输出 `up 3 min` / `6.8.0-31-generic` / `free -m` 全表，`duration_ms=31` |
| `tools/call logs` | 真实 journal 行（`ai-shell-kiosk.sh[977]` 的 xkbcomp 警告） |
| `tools/call screenshot` | `image/png`，base64 长度 73,572，解出 **1280×800**；图里是真桌面（4 个桌面图标 + 右下角 AI 胶囊） |

截屏存证：`docs/evidence/remote/mcp-screenshot-external.png`
——1,280×800，55,179 字节，sha256 前 16 位 **`3b09a8d31dafa7bb`**。

## 5. 客户端注意事项（踩过的坑）

1. **PowerShell / cmd 下别用 `--data-binary '$body'`**：单引号会被 shell 吃掉，服务端收到 `method`
   为 `null`，按 JSON-RPC 规范回 `-32601`（Method not found）。**这不是服务端 bug。**
   正确写法：请求体先落成文件，再 `curl --data-binary @req.json`。
2. **请求体是 JSON-RPC 2.0 信封**：
   `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"exec","arguments":{"cmd":"uptime"}}}`；
   `initialize` 之后不需要 `notifications/initialized`（无状态端点，发 202 也无害）。
3. **`screenshot` 走 MCP 是 image content block（base64）**；要原始 PNG 用 REST `GET /api/v1/screenshot`。
4. **token 不进 URL**，一律 `Authorization: Bearer`；仓库与镜像里都不写 token（README 第 5 条铁律）。

## 6. 已知边界

- 无状态 Streamable HTTP：**没有 SSE 推送**，也**不实现** resources / prompts / sampling（用户允许的偏差范围）。
- 空闲 90 秒服务进程退出（socket 仍在，下次请求由 systemd 重新拉起），首次调用有 ~0.2s 冷启动。
- `exec` 上限 120 秒、`logs` 上限 500 行：这是给 AI 客户端用的控制面，不是跑批通道（长任务走 `tasks`）。
- 只能局域网访问：QEMU user-mode NAT 下宿主要做 `hostfwd`；真机直接用网卡 IP。
- 还没做：TLS（局域网明文）、多用户、审计落盘。

## 7. 历史：v1（2026-11-26 上午，网页版）

第一版三块：状态 / 命令 / 桌面截图，`/api/status` `/api/cmd` `/api/shot` + 配对码。
证据（`/srv/ai-host-os/run/remote/`，脚本 `tools/qemu-ci/remote-verify.sh`）：
鉴权 `no_code_http=401`；命令执行 `{"rc":0,"out":" 16:09:44 up 1 min, 2 users ..."}`；
空闲零常驻（`ai-remote.service → inactive`、`ps -eo args | grep -c "[a]i-remote.py" → 0`）；
Windows 侧浏览器打开：`docs/evidence/remote/console.png`，看板与配对码：`docs/evidence/remote/board.png`。
v1 的「nftables 默认丢包没落」那条已在 v2 前的镜像重建里补上（`ai-remote-nft.service`，见 `docs/evidence/apps/nft-ruleset.txt`）。
