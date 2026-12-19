# API-UI.md — 桌面 shell HTTP API 参考

> 服务方：`ai-fused` 进程内的本地只读/动作 HTTP 服务（D15，见 `ARCHITECTURE.md`）。
> 消费方：`os-image/ui/` 的桌面 shell 页面（Chromium kiosk）。
> 代码位置：`crates/ai-fused/src/main.rs`（`ui_handle` 及相关函数）。
> 本文件是前端实现与验收的唯一接口口径；与代码不一致时以代码为准并回来改本文件。

## 0. 总览与硬约束

- 监听：`127.0.0.1:<随机端口>`；端口写在 `/run/ai-host/ui.port`，每次开机随机。
- 静态文件白名单（只服务这 4 个，别的路径 404）：
  `/`（`index.html`）、`/app.css`、`/app.js`、`/pinyin-table.js`。
  **新增静态文件必须先改 `ui_static()`**；前端不要假设能放任意资源文件。
- 认证：除静态文件外，所有 `/api/*` 必须带请求头 `X-Ai-Token: <token>`。
  - token 由服务端在返回 `index.html` 时替换占位符注入到
    `window.__AI_TOKEN__="__AI_TOKEN_VALUE__"`；同时注入浏览器池帧流的
    `window.__BR__={port:"__BR_PORT__",token:"__BR_TOKEN__"}`。
  - 页面必须立刻把 token 搬进 `sessionStorage` 并 `delete window.__AI_TOKEN__`，之后请求只走
    `X-Ai-Token` 头；**禁止把 token 放进 URL、日志、DOM 文本、localStorage**。
  - 没带 / 带错 token 一律 `401`，body 是 `{"error":"unauthorized: token required"}`。
- 响应：除静态文件和 `/api/icon`、`/api/result_file` 的二进制外，一律 `application/json`；
  全部 `Cache-Control: no-store`，带 `X-Content-Type-Options: nosniff`。
  返回 `index.html` 时带 CSP（禁外链脚本/样式/图片/字体，`connect-src` 仅 `'self'` 与 `http://127.0.0.1:*`）。
- 错误约定：
  - 认证/找不到：HTTP `401` / `404` + `{"error": ...}` 或 `{"ok":false,"error":...}`；
  - 动作类 POST 的业务失败（状态机拒绝、非法参数）：HTTP `200` + `{"ok":false,"error":"<中文说明>"}`
    （`error` 里常带 `EINVAL:` / `EPERM:` 前缀）。前端必须检查 `j.ok === true`，不能只看 HTTP 状态。
  - 请求体上限 256KB；`Content-Length` 必须正确（用 `fetch` + `JSON.stringify` 即可）。

## 1. 任务模型

### 1.1 六态（`/ai/tasks/*` 契约）

| state | 中文 | 含义 |
| --- | --- | --- |
| `waiting` | 待处理 | 两种语义，靠 `has_handoff` / `handoff.tab_origin` 区分：<br>① 无 handoff = **待批准**（L2 审批，`approval.state=pending`）<br>② 有 handoff = **等你确认 / 等你接管**（AI 停在需要人处理的页面） |
| `running` | 运行中 | AI 正在执行 |
| `paused` | 已暂停 | 人暂停 |
| `manual` | 你在操作 | 独占态：人占着浏览器，AI 任何写入返回 `manual_locked` |
| `done` | 已完成 | 结果可看 |
| `cancelled` | 已停止 | 不可恢复（重跑=新任务） |

### 1.2 迁移表（人可触发的动作）

| 当前状态 | 允许的 `op`（`POST /api/ctl`） | 说明 |
| --- | --- | --- |
| `waiting`（待批准） | `approve`、`takeover`、`stop` | `approve` 需审批单未过期，令牌由服务端代填 |
| `waiting`（等你接管） | `takeover`、`stop` | `takeover` → `manual` |
| `running` | `pause`、`takeover`、`complete`、`stop` | |
| `paused` | `resume`、`takeover`、`complete`、`stop` | |
| `manual` | `handback`、`complete`、`stop` | `handback` → `running`，需要 `handoff` 域名（服务端从 state.json 代取） |
| `done` / `cancelled` | 无 | 只能看结果 |

AI 侧独有的动作（前端不能直接发）：`request_handoff`（`running → waiting`，带 `tab_origin`、`reason`）。

### 1.3 任务对象（`/api/tasks` 的 `tasks[]` 元素 / `/api/task` 的 `task`）

```json
{
  "id": "tmdemo123abc",
  "label": "DEMO_ORDER",
  "state": "waiting",
  "step": "1/3",
  "stage": 1,
  "stage_total": 3,
  "elapsed_sec": 12,
  "created_at": 1795400000,
  "updated_at": 1795400012,
  "goal": "整理本周订单",
  "prompt": "整理本周订单",
  "kind": "browser",
  "level": "L2",
  "scopes": ["/work/demo"],
  "results_dir": "/work/tmdemo123abc/results",
  "steps": ["打开后台", "整理订单", "导出"],
  "has_handoff": false,
  "tab_origin": "example.com",
  "handoff": { "tab_origin": "example.com", "reason": "captcha", "requested_at": 1795400000 },
  "approval": {
    "state": "pending",
    "scopes": ["/work/demo"],
    "ttl_s": 300,
    "requested_at": 1795400000,
    "expires_at": 1795400300,
    "approved_at": null,
    "approved_scopes": null
  },
  "actions": ["approve", "takeover", "stop"]
}
```

字段说明：

- 必有：`id` `label` `state` `step` `elapsed_sec` `created_at` `updated_at` `goal` `prompt`（= `goal`，兼容旧字段）
  `kind` `level` `scopes` `results_dir` `actions` `has_handoff`。
- `steps` / `stage` / `stage_total`：仅当 state.json 里有 `steps` 或 `step` 可解析时出现。
- `handoff` / `tab_origin`：仅当 AI 请求过交接时出现；没有 `handoff_token`（永不下发页面）。
- `approval`：仅 L2 任务出现；`state` ∈ `pending` | `approved` | `expired`；**没有 `token`**。
- `actions`：服务端按当前状态算好的「人可执行动作」，顺序即推荐展示顺序；前端直接按它渲染按钮即可，
  不要自己发明状态或动作。动作的中文文案见 §3。

## 2. 端点参考

### GET `/api/tasks`

```json
{
  "states": { "waiting": 1, "running": 2, "paused": 0, "manual": 1, "done": 3, "cancelled": 0 },
  "waiting_approval": 1,
  "waiting_handoff": 0,
  "tasks": [ /* 任务对象，按 elapsed_sec 倒序，最多 50 个由前端截断 */ ],
  "updated_at": 1795400012,
  "tz": "Asia/Shanghai"
}
```

- `states`：六态计数（计数含全部任务）。
- `waiting_approval` / `waiting_handoff`：把 `waiting` 拆成「待批准」与「等你接管」两种。
- `tz`：本机时区名（给时钟用，可能为 `UTC`）。
- 顶部状态栏建议：`{running} 项运行中 · {waiting_handoff + manual} 项待接管`；待接管为 0 时整段隐藏。

### POST `/api/task_new`

请求体：

```json
{ "prompt": "整理本周订单", "scopes": ["/work/demo"], "kind": "browser", "ttl_s": 900 }
```

- `prompt`（必填，≤20000 字节；也接受 `goal`）。
- 可选：`label`（须匹配 `^[A-Z0-9_]{1,32}$`，否则忽略并自动生成）、
  `kind` ∈ `files|browser|shell|mixed`（默认 `browser`）、`level` ∈ `L1|L2`、
  `scopes`（字符串数组，≤50 项，每项 ≤512 字）、`ttl_s`（60–3600，默认 900）、
  `result_dir`（须以 `/work/` 开头，可选）。
- 缺省等级推导：`browser` / `shell` / `mixed` 或 `level=L2` → **L2（进入 `waiting` 等批准）**；
  `files` 且未显式 L2 → L1（直接 `running`）。

响应：`{"ok":true,"prompt":"…","task_id":"t…","label":"AI_1A2B3C4D","reply":"…"}`
或 `{"ok":false,"error":"…"}`（如 `prompt required` / `TASK_NEW_FAILED` / 状态机拒绝原因）。

### POST `/api/ctl`

请求体：`{"task_id":"t…","op":"approve"}`（可选 `"tab_origin":"example.com"`）。

- `op` ∈ `approve` `takeover` `handback` `pause` `resume` `complete` `stop`
  （`cancel` / `cancelled` 是 `stop` 的别名）。
- 令牌处理：`approve` 的 `req_id`、`takeover`/`handback` 的 `handoff_token` 和 `tab_origin`
  **全部由服务端从 state.json 代填**；页面不需要也拿不到它们。
  这保持了「AI 无法自批、无法伪造交还」的同一条闸门（人 = 本地桌面上带 `X-Ai-Token` 的页面）。
- 成功：`{"ok":true,"task_id":"t…","from":"waiting","state":"running"}`。
- 失败：`{"ok":false,"error":"EPERM: …"}` / `EINVAL: 非法迁移 …` 等；前端把 `error` 原样给用户看。

### POST `/api/handback`（兼容旧 UI）

请求体：`{"task_id":"t…"}`（`tab_origin` 可选）。

按当前状态分派：`manual` → 执行 `handback`；`waiting` → 执行 `takeover`；其余状态返回错误。
**新前端请直接用 `POST /api/ctl`**，不要用这个入口。

### GET `/api/task?id=<task_id>`

单任务详情。成功：`{"ok":true,"task":{…任务对象…, "history":[…], "log_tail":"…", "log_bytes":123, "results":[{"name":"result.txt","size":41,"content_type":"text/plain; charset=utf-8"}]},"updated_at":…}`；
找不到：HTTP `404` + `{"ok":false,"error":"TASK_NOT_FOUND"}`。

- `history`：`[{from,to,action,ts,actor,reason?}]` 最近 50 条（旧→新）。
- `log_tail`：`/var/lib/ai-host/tasks/<id>/log.txt` 的末尾 ≤16KB 文本；`log_bytes` 是全文大小。
- `results`：结果文件清单（不含正文；正文用 `/api/results` 或 `/api/result_file`）。

### GET `/api/results?task_id=<可选>`

不带 `task_id` 时取「最近有 results 目录的任务」（按 state.json mtime 倒序）。

```json
{ "ok": true, "task_id": "t…", "dir": "/var/lib/ai-host/work/t…/results",
  "files": [ { "name": "result.txt", "size": 41, "content": "…≤8KB 时给正文，否则 null…" } ] }
```

> 注意 `dir` 是后端真实路径；前端展示用任务对象的 `results_dir`（`/work/<id>/results`）。

### GET `/api/result_file?task_id=<id>&name=<文件名>`

按需取结果文件原始字节（适合大文件预览/下载）。

- `name` 只允许 results 目录下的单层文件名：不含 `/`、`\`、`..`，不能以 `.` 开头；单文件 ≤32MB。
- `Content-Type` 按扩展名白名单：文本类（txt/md/log/csv/html/xml/…）一律 `text/plain; charset=utf-8`
  （HTML 不会当页面执行）；`json` → `application/json`；png/jpg/webp/gif/svg/pdf 对应类型；其余 `application/octet-stream`。
- 找不到：`404` `{"ok":false,"error":"FILE_NOT_FOUND"}`。

### GET `/api/apps`

`{"ok":true,"apps":[{"id":"foot.desktop","name":"终端","icon":"…","exec":"foot","category":"系统"}]}`

- 实时扫描 `/usr/share/applications` 与 `/usr/local/share/applications` 的 `.desktop`。
- `category` 只有三类：`办公` / `创作` / `系统`。`办公` 未预装时 `apps[]` 里没有办公项（旧 UI 用
  ArtCraft Launcher 占位：`ai.storyteller.artcraft-launcher.desktop`，名字含「ArtCraft」）。

### GET `/api/icon?id=<app_id>`

返回图标二进制（png/svg/xpm，带正确 Content-Type）。找不到 `404`。
需带 `X-Ai-Token`，所以不能直接 `<img src>`：用 `fetch` + `Blob` + `URL.createObjectURL`（并缓存）。

### POST `/api/launch`

请求体 `{"id":"foot.desktop"}`（必须是 `/api/apps` 扫到的 id）。

- 成功：`{"ok":true,"app":"终端","id":"foot.desktop","cmd":"foot","log":"/tmp/app-foot.desktop.log"}`。
- 失败：`{"ok":false,"error":"APP_NOT_FOUND"}` 或 `BINARY_NOT_INSTALLED`（带 `app`、`cmd`）。

### GET `/api/search?q=<关键词>`

`{"ok":true,"query":"…","apps":[{id,name,icon,exec,category}],"files":[{path,size,mtime,kind,…}]}`

- `apps`：`/api/apps` 里按 name/id/exec 不区分大小写子串匹配，最多 12 个。
- `files`：`q` 长度 ≥2 时走 workspaced 索引（`/work/` 前缀 + `*q*` 文件名，最多 10 条）；可能为空或索引未起。
- 文件项没有 `name` 字段，展示时从 `path` 取 basename。

### POST `/api/panel`

请求体 `{"op":"expand"|"collapse"|"toggle"}`。透传 `ai-panel.sh` 输出的 JSON（含 sway 树里的真实 rect）
或 `{"ok":false,"error":"PANEL_SCRIPT_FAILED","detail":"…"}` / `op must be expand|collapse|toggle`。
窗口几何由后端改，页面只需按自身宽度自适应：**宽度 < 600px 视为胶囊态**（`body.capsule-mode`），
点击胶囊调 `expand`；展开态下按 `Esc` 在 layer 模式下调 `collapse`。

### GET `/api/spaces`

直接返回 `ai-browserd` 落盘的 `/var/lib/ai-host/browser/pool.json`（可能缺省为 `{"spaces":[]}`）：

```json
{ "ts": 1795400000, "active_spaces": 1, "evictable_spaces": 0, "ram_mb": 66,
  "quota": {"active_max":4,"evictable_max":15}, "browser_mode":"headless", "pss_mb":215.0,
  "spaces": [{"space_id":"s…","domain":"example.com","mode":"headless","state":"active-visible",
              "pinned":false,"account_id":null,"egress_id":null,"pace_ms":0,"inflight":0,"queued":0}],
  "domains": [{"domain":"example.com","inflight":0,"queued":0}],
  "cdn": {"port":0,"endpoint":"tcp://127.0.0.1:…","pid":123} }
```

### GET `/api/system`

```json
{ "ok": true,
  "info": { "ts":…, "kernel":"…", "host":{"hostname":"…","vendor":"…","model":"…","arch":"x86_64"},
            "cpu":{"model":"…","cores":4,"load_1m":0.12},
            "memory":{"total_mb":3910,"available_mb":3317,"used_mb":592,"zram":{…可选}},
            "battery":{"present":false,…}, "disk":{…}, "thermal":{"temp_c":45}/*可选*/ },
  "power": { "mode":"active", "since":…, "lid_policy":"ignore", "dpms":"on", "power_source":"ac" },
  "network": { "ts":…, "hostname":"…", "links":[{"name":"eth0","kind":"ethernet","up":true,"ipv6":[…]/*可选*/}],
               "im_gateway":{"provider":"none","online":false,"reconnect_backoff_s":0},
               "tailscale":{"enabled":false,"online":false} },
  "tz": "Asia/Shanghai", "updated_at": … }
```

（`info` / `power` / `network` 与 `/ai/system/{info,power,network}` 同一份实现，字段以实际返回为准。）

### GET `/api/pair`

`{"code":"123456","expires":1795400300,"ip":"192.168.1.20","port":8080,"url":"http://192.168.1.20:8080"}`

配对码 6 位、5 分钟有效（过期由 `ai-remote` 轮换）；页面展示 `url` + `code`，供另一台设备的浏览器打开。

### GET `/api/mcp`

原样转发 `ai-remote` 写的 `/run/ai-host/mcp.json`（还没生成时 `{"ok":false,"error":"MCP_NOT_READY"}`）：

```json
{ "url": "http://192.168.1.20:8080/mcp", "token": "ai_…", "line": "MCP http://… token: ai_…",
  "ip": "192.168.1.20", "token_id": "…", "qr_svg": "<svg …>…</svg>", "generated_at": 1795400000 }
```

**敏感**：`token` / `line` / `qr_svg` 只在本机屏幕展示，不进 URL/日志/外发；`line` 可点击复制。

## 3. `actions` → 按钮文案与行为建议

| action | 建议文案 | 调用 | 备注 |
| --- | --- | --- | --- |
| `approve` | 批准并开始 | `POST /api/ctl {task_id, op:"approve"}` | 仅 `waiting` 且 `approval.state === "pending"` 时出现；可展示 `approval.scopes` / 过期时间 |
| `takeover` | 我来接管 | `POST /api/ctl {task_id, op:"takeover"}` | `waiting`(有 handoff) 或 `running`/`paused` → `manual`；展示 `handoff.tab_origin`（只显域名） |
| `handback` | 交还 AI 继续 | `POST /api/ctl {task_id, op:"handback"}` | 仅 `manual` → `running` |
| `pause` | 暂停 | `POST /api/ctl {task_id, op:"pause"}` | `running` → `paused` |
| `resume` | 继续执行 | `POST /api/ctl {task_id, op:"resume"}` | `paused` → `running` |
| `complete` | 标记完成 | `POST /api/ctl {task_id, op:"complete"}` | `running`/`paused`/`manual` → `done` |
| `stop` | 停止 | `POST /api/ctl {task_id, op:"stop"}` | → `cancelled`；对浏览器类任务要提示「已发生的网站操作不可撤销」 |

- 按钮动作期间置 `disabled`，成功后重拉 `/api/tasks`；失败把 `error` 显示在按钮旁或状态行，然后恢复可点。
- 「查看结果」不是 action：`state ∈ done|cancelled` 或任务有 results 时都可打开结果区（调 `/api/task?id=` 或 `/api/results`）。
- 接管卡（`manual` / `waiting` + `has_handoff`）：显示域名 `handoff.tab_origin`（没有就「(未知域名)」）、
  标题「浏览器 · 你在操作 / 等你接管」；`manual` 态不显示「我来接管」。
- 步骤条四步：`批准 → AI 执行 → 等你确认 → 完成`（`cancelled` 不显示当前步）：
  `done→3`；`manual→2`；`running/paused→1`；`waiting` 且 `has_handoff→2`、否则 `0`；`cancelled→-1`。

## 4. 自动化回归对 DOM 的依赖（**改前端不能破**）

`tools/qemu-ci/demo-flow.sh` 用 CDP 直接读这些 id / class / 全局函数：

| 来源脚本 | 依赖 |
| --- | --- |
| `ui-open-menu.js` | `#start-btn`（点击）、`#startmenu`（`.hidden` 属性） |
| `ui-close-menu.js` | 全局函数 `toggleStart(false)`、`#startmenu.hidden` |
| `ui-menu-check.js` | `#startmenu` `#ai-input` `#sm-apps`、`.sm-app`（磁贴数量）、`#sm-more`（文本以「还有 N 个」开头）|
| 内联一次点击检查 | `#sm-input`（点击后 `document.activeElement.id === "sm-input"`；真按键落在 value 末尾） |
| 内联候选条检查 | `#ime-bar`（`.hidden === false`；里面至少 3 个含汉字的短文本节点；按数字键 1 后 `#sm-input.value` 含汉字） |
| `ui-task-check.js` | `#tasks`（`innerText` 含 `waiting`/`DEMO_ORDER`/`等你确认`/`manual`/`你在操作`/`交还 AI 继续`/`running`/`done`/`result.txt`）、`#status`、`#docs`、`#docs-empty`、`.badge`/`.state`/`.chip`（状态徽标）、`.step`、`#tasks button` 文案、`body.capsule-mode` |
| `readability-check.js` | `#capsule`、`.desk`、`#tasks *`、`#docs *`、`#empty`、`.card`、`.field`、`.act`、`.step`、`.badge`、`.sm-cat`、`.sm-app`、`.panel`、`#docs`、`#tasks`；要求关键文字 `opacity:1`/`filter:none`/`mix-blend-mode:normal`，祖先链 opacity 乘积 ≥0.99，无未结束动画；`[hidden]` 必须 `display:none !important`（见 `docs/specs/DESKTOP-UI.md` §6.1） |
| 像素检查 | 01 桌面 4 个图标格（由 `ai-desktop` 背景层画，不在本页面）；02 面板展开；03/04/06 可读性；05 结果区 |

另外：`readability-check.js` 从 `:root` 读 `--ink` / `--muted` 做对比度检查（主文字 ≥4.5、次要 ≥3.0），
**CSS 变量名必须保留**：`--paper --panel --field --ink --muted --accent --accent-hover --sage --line --highlight --warning --shadow --radius --bar`。

页面由 `ai-fused` 在 `index.html` 中替换 `__AI_TOKEN_VALUE__` / `__BR_PORT__` / `__BR_TOKEN__` 三个占位符
（`index.html` 必须有 `window.__AI_TOKEN__="__AI_TOKEN_VALUE__"` 与 `window.__BR__` 这段内联脚本）。
`pinyin-table.js` 在有人输入时才动态加载（`window.AI_PINYIN_TABLE`）。

## 5. 本次（后端打磨）新增/变更

- `POST /api/ctl` 新增支持 `approve` / `takeover` / `handback`；`approve` 令牌由服务端代填；`cancel`/`cancelled` → `stop`。
- `POST /api/handback` 兼容旧 UI：`manual → handback`、`waiting → takeover`。
- `GET /api/tasks` 每个任务新增：`goal`（修了 `prompt` 永远空的老 bug）、`kind` `level` `created_at`
  `updated_at` `approval`（无 token）`handoff`（无 token）`actions` `has_handoff`；顶层加 `waiting_approval` / `waiting_handoff`。
- 新增 `GET /api/task`、`GET /api/result_file`、`GET /api/system`。
- `POST /api/task_new` 接受可选 `label` / `kind` / `level` / `scopes` / `ttl_s` / `result_dir`；
  修了中文提示词推导出非法 `label` 导致建任务必失败的问题；成功后只返回 `task_id`（不回传审批 token）。
- HTTP 读取改为循环读满 `Content-Length`（上限 256KB），>8KB 的提示词不再被截断成非法 JSON。
- `index.html` 响应加 CSP 与 `nosniff` / `Referrer-Policy: no-referrer`。
- `workspaced` 状态机：`paused/manual → complete` 补齐；`ctl approve` 必须带 `req_id` + `actor=human`（修复自批绕过）。
