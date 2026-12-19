# FRONTEND-PROMPT.md — 给 Gemini 的前端重做提示词（复制即用）

> 用法：新开一个 Gemini 会话，**把下面代码块里的整段提示词贴进去**，同时上传/附上这几个文件（按重要性）：
> 1. `docs/API-UI.md`（后端接口唯一口径，必附）
> 2. `os-image/ui/index.html`、`os-image/ui/app.css`、`os-image/ui/app.js`（现有实现，必附）
> 3. `docs/specs/DESKTOP-UI.md`（设计令牌 / 可读性硬约束 / 键盘规格，必附）
> 4. 截图：`docs/evidence/demo-flow/01-desktop.png` ~ `06-done.png`（给它看现状，可选）
>
> Gemini 交付 3 个文件的完整源码后，直接覆盖 `os-image/ui/` 同名文件，重建镜像/热注入后跑
> `bash tools/qemu-ci/demo-flow.sh`（六幕 + 可读性 + DOM 断言），失败再用文末「提示词 B」贴报错迭代。
> 后端接口有疑问先看 `docs/API-UI.md`，不要让它改后端或新增静态文件（`ai-fused` 的 `ui_static` 只白名单 4 个文件）。

---

## 提示词 A（主任务，整段复制）

```text
你是一位资深前端工程师 + 产品设计师。请为一个叫「极简 AI 主机 OS（ai-host-os）」的项目，重做它的桌面 shell 前端页面。这是一个跑在本地 Chromium kiosk 里的单页应用，后端是同机 127.0.0.1 上的一个本地 HTTP 服务（ai-fused），页面只负责「AI 任务台」：把任务状态说清楚、把必须由人来的那一刻交给人、其余时间安静。

【必读材料（见附件）】
- docs/API-UI.md：后端 HTTP API 的唯一口径（所有端点、字段、状态机、actions 表、DOM 钩子都在里面）。
- docs/specs/DESKTOP-UI.md：设计令牌、可读性硬约束、键盘与无障碍规范。
- os-image/ui/index.html / app.css / app.js：现有实现，请通读；其中 IME 候选条、胶囊/面板两种形态、一次点击聚焦、token 注入、结果区空态互斥等机制是踩过坑的，必须保留或做得更好。
- docs/evidence/demo-flow/01-desktop.png ~ 06-done.png：现有六幕截图。

【运行环境与硬约束（违反任何一条即不通过）】
1. 只改/只输出三个文件：os-image/ui/index.html、os-image/ui/app.css、os-image/ui/app.js。不得新增静态文件（后端 ui_static 只白名单 index.html / app.css / app.js / pinyin-table.js）。不要 ES module import，app.js 作为普通 <script src="/app.js"> 加载。
2. 纯原生 HTML + CSS + JavaScript（Chromium 131，ES2020 可用）。禁止任何框架、构建步骤、TypeScript、第三方库、CDN。
3. 页面由后端在 http://127.0.0.1:<随机端口>/?desktop=1 提供（有时带 &layer=1）。产品是离线优先的，响应头带 CSP：
   default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self'; connect-src 'self' http://127.0.0.1:*。
   因此禁止外链字体/图片/脚本/样式表，禁止 eval / new Function / setTimeout(字符串)，禁止内联事件属性里塞大段逻辑。
4. index.html 必须保留这段内联注入脚本（后端会做字符串替换）：
   <script>window.__AI_TOKEN__="__AI_TOKEN_VALUE__";window.__BR__={port:"__BR_PORT__",token:"__BR_TOKEN__"};</script>
   app.js 首屏立刻把 __AI_TOKEN__ 搬进 sessionStorage 并 delete window.__AI_TOKEN__；之后所有 /api/* 请求带请求头 X-Ai-Token；token 绝不允许出现在 URL、日志、DOM 文本、localStorage 里。
5. 只做 light 主题（温暖纸感「AI 任务台」）。所有颜色/圆角/栏高必须在 :root 定义一次并引用变量，禁止组件内硬编码色值；必须保留这些变量名：--paper --panel --field --ink --muted --accent --accent-hover --sage --line --highlight --warning --shadow --radius --bar，取值见 DESKTOP-UI.md §1（--paper:#f5f3ea; --panel:#f7f5ed; --field:#eeede3; --ink:#28342c; --muted:#586256; --accent:#355749; --accent-hover:#29483b; --sage:#64795e; --line:#d0cfc1; --highlight:#e4e7da; --warning:#86510d; --radius:15px; --bar:51px）。字体只用系统 CJK 栈（-apple-system, "PingFang SC", "Microsoft YaHei", "Noto Sans CJK SC", sans-serif），不打包任何字体文件。图标用内联 SVG（currentColor，单枚 ≤2KB）或纯 CSS/文字，不引外链图标库。静态资源总量（HTML+CSS+JS）目标 ≤150KB。
6. 可读性硬约束（有自动化断言 readability-check.js，见 DESKTOP-UI.md §6.1）：
   - 面板内正文（任务卡、步骤条、允许读取、保存位置、接管卡、结果正文、审批卡）任何时候必须是实色：不得用页面级/容器级 opacity、filter、mix-blend-mode、半透明白纱遮罩来表达菜单打开、失焦、加载等状态；从 .desk 到 html 的 opacity 乘积必须 ≥0.99（.step.todo 这类设计性淡化可以但别影响文字实读）。
   - 所有可能被 display:flex/block 覆盖 hidden 属性的元素，必须写 `[hidden]{display:none !important}`（重点：#capsule、#ambient、#screen、#ime-bar、#startmenu、#sm-results、#sm-more、#docs-empty、#docs）。
   - 面板区（.panel/.desk/#tasks/#docs）不得残留未结束的动画（入场淡入必须在截图前结束，不用 forwards 长动画）。
   - 对比度：--ink 文字对底色 ≥4.5:1；--muted 次级文字 ≥3.0:1。
7. 安全：所有来自后端的字符串（label、goal/prompt、scopes、文件名、文件内容、日志、错误消息、应用名、exec、域名、配对码等）必须 esc() 转义或 textContent 写入；任务窗里的链接不可点；待机看板只显示聚合数字（运行中/待接管/时钟），绝不显示任务标题、文件名、域名、URL；/api/mcp 的 qr_svg 只允许插入以 "<svg" 开头的字符串。
8. 自动化回归钩子（tools/qemu-ci/demo-flow.sh 用 CDP 直接读/点，必须保留；详见 API-UI.md §4）：
   - `#start-btn`（点击打开/关闭开始菜单）；`#startmenu`（用 hidden 属性控制显隐）；全局函数 `window.toggleStart(false)` 必须存在（自动化直接调用它关菜单）；`#sm-input`、`#sm-results`、`#sm-apps`（内含 .sm-app 磁贴）、`#sm-more`（文本以「还有 N 个」开头，溢出时必须显示）、`#ai-input`、`#ai-state`。
   - `#capsule`（胶囊态显示，hidden 控制）；`body.capsule-mode` 在窗口宽度 <600px 时由 JS 加上；`#status`（aria-live="polite"）；`#clock`；`#tasks`（任务列表）；`#empty`（空态文案「还没有任务」）；`#docs`、`#docs-task`、`#docs-empty`、`#docs-files`；`#ambient`（含 `#amb-running`、`#amb-waiting`、`#amb-pair`、`#amb-mcp`、`#amb-qr`）；`#ime-bar`；`#screen`。
   - 任务卡上必须有 `.badge`（或 .state/.chip）元素且文本里包含英文状态词（waiting/running/paused/manual/done/cancelled —— 例如 "waiting · 待批准"），必须有 .step 元素（四步：批准 / AI 执行 / 等你确认 / 完成），必须渲染按钮（纯 <button>）。
   - 六幕断言会检查整页可见文本包含：03 幕：waiting、DEMO_ORDER、等你确认；04 幕：manual、你在操作、交还 AI 继续；05 幕：running、result.txt、41 字节；06 幕：done、result.txt、41 字节。文件大小文案必须严格是「<N> 字节」（如 `result.txt · 41 字节`）。
   - 中文输入：在 #sm-input 里真实键入字母后 #ime-bar 必须显示（hidden=false），里面至少 3 个含汉字的候选项，按数字键 1（或空格/回车）把拼音替换成对应候选汉字上屏并触发 input 事件（沿用现有 app.js 的页面内拼音兜底实现，数据源 window.AI_PINYIN_TABLE / /pinyin-table.js，不要改它、不要改名 #ime-bar）。
   - 一次点击聚焦：#sm-input 必须支持「点一下就能打字」（pointerdown 捕获阶段补 focus，沿用现有做法）。
   - 空态互斥：有结果文件时 #docs-empty 必须 hidden=true 且文本清空（或至少不显示「这个任务还没有产出文件」）；无文件时显示空态文案。

8. 老机性能预算（目标机是 4GB 内存 + 慢速内存/慢 CPU/慢存储的老笔记本或千元迷你主机）：
   - 轮询 `/api/tasks` 间隔 1–2s；`document.hidden` 或胶囊态（<600px）时放慢到 5s；连续失败指数退避（上限 15s）但不停止重试。
   - 不要常驻 CSS 动画 / requestAnimationFrame 循环；只允许交互瞬间的短过渡（且不能留在未结束状态，可读性断言会查）。时钟 1s 粒度就够，且值没变时不要写 `textContent`。
   - 轮询响应内容没变时不要整块重建 DOM / innerHTML（先比对或只更新变化的节点），避免慢机上的重排 + GC 抖动；避免每次轮询 `JSON.stringify` 全量数据或重复解码 base64 图片。
   - 图标与结果图片用 `URL.createObjectURL` 缓存，切换/刷新后 `revokeObjectURL`；不要在轮询里重复 fetch 不变的东西（`/api/apps` 打开菜单时才取并缓存；`/api/system` 打开时取 + 10s 刷新；`/api/pair` 30s、`/api/mcp` 60s）。
   - 所有 `setInterval` 回调要能在页面隐藏时跳过重活；定时器数量保持个位数；事件监听器一次性绑定，不要在每次渲染里重复 addEventListener 到常驻节点上。

【后端接口速查（完整字段/错误语义以 docs/API-UI.md 为准）】
认证：所有 /api/* 带 X-Ai-Token；401 → 页面展示可读错误提示（不要白屏）。动作类 POST 失败通常是 HTTP 200 + {ok:false,error}，必须检查 j.ok。
- GET /api/tasks → {states:{waiting,running,paused,manual,done,cancelled}, waiting_approval, waiting_handoff, tasks:[任务对象], updated_at, tz}
  任务对象：id,label,state,step,stage?,stage_total?,elapsed_sec,created_at,updated_at,goal,prompt,kind,level,scopes[],results_dir,steps?[],has_handoff,tab_origin?,handoff?{tab_origin,reason,requested_at,taken_at?,returned_at?},approval?{state:pending|approved|expired,scopes,ttl_s,requested_at,expires_at,approved_at,approved_scopes},actions[]。
  actions 是服务端按状态算好的人可执行动作（顺序即推荐顺序）：waiting 待批准→["approve","takeover","stop"]；waiting 等你接管→["takeover","stop"]；running→["pause","takeover","complete","stop"]；paused→["resume","takeover","complete","stop"]；manual→["handback","complete","stop"]；done/cancelled→[]。前端只按 actions 渲染按钮，不要自己发明状态/动作。
- POST /api/ctl {task_id, op} → op ∈ approve|takeover|handback|pause|resume|complete|stop。成功 {ok:true,task_id,from,state}；失败 {ok:false,error}。令牌全部由服务端代填，页面不要传令牌。
- POST /api/task_new {prompt, scopes?, kind?, level?, ttl_s?, label?, result_dir?} → 成功 {ok:true,task_id,prompt,label,reply}；失败 {ok:false,error}。注意：kind 为 browser/shell/mixed（默认 browser）时任务为 L2，会先进入 waiting 待人批准；files 为 L1 直接 running。
- GET /api/task?id= → {ok:true,task:{…任务对象, history[], log_tail, log_bytes, results:[{name,size,content_type}]}, updated_at}；404 → {ok:false,error:"TASK_NOT_FOUND"}。
- GET /api/results?task_id= → {ok:true,task_id,dir,files:[{name,size,content}]}（≤8KB 的文本才有 content，否则 null）；GET /api/result_file?task_id=&name= → 原始字节（文本/图片/pdf 等，按 Content-Type 展示或下载）。
- GET /api/apps → {ok:true,apps:[{id,name,icon,exec,category:"办公"|"创作"|"系统"}]}；GET /api/icon?id= → 图片二进制（需 fetch+Blob+createObjectURL，不能直接 <img src>）；POST /api/launch {id} → {ok:true,app,id,cmd,log} 或 {ok:false,error,app?,cmd?}。
- GET /api/search?q= → {ok:true,query,apps:[…],files:[{path,size,mtime,kind,…}]}（文件项没有 name，取 path 的 basename）。
- POST /api/panel {op:"expand"|"collapse"|"toggle"}（点击胶囊调 expand；layer 模式 Esc 可调 collapse）。窗口几何由后端/sway 管理，页面只按宽度自适应：<600px 为胶囊态，否则为面板（约 900×620）。
- GET /api/spaces → pool.json（spaces[] 等，用于可选的业务空间画面）。
- GET /api/system → {ok:true, info:{host,cpu,memory,battery?,disk,thermal?}, power:{mode,since,lid_policy,dpms,power_source}, network:{hostname,links[],im_gateway,tailscale}, tz, updated_at}。
- GET /api/pair → {code,expires,ip,port,url}；GET /api/mcp → {url,token,line,ip,qr_svg,generated_at} 或 {ok:false,error:"MCP_NOT_READY"}。
- 静态：GET /api/icon、/api/result_file 返回二进制；其余 JSON；一律 Cache-Control: no-store。

【界面与功能需求】
整体信息架构建议：桌面 shell 是一个两形态面板（胶囊 420×64 / 展开 900×620），展开态内含「开始菜单（开始/搜索/应用磁贴/跟 AI 说）」+「任务台（任务列表、审批卡、接管卡、结果区）」+ 可切换的「系统」「远程接入」「结果」视图。要求信息清楚、层级干净、温暖克制（纸色底 + 墨绿主色 + 琥珀警示），不要花哨、不要玻璃拟态、不要深色主题、不要紫色渐变。

P0（必须做好）：
1) 胶囊态（#capsule）：显示状态点 + 「AI 主机」+ 当前摘要（如「2 项运行中 · 1 项待接管」，无任务时安静提示）。点击 → POST /api/panel {op:"expand"}。胶囊态下不显示主面板内容。
2) 面板顶栏：左侧标题（如「AI 主机」/「任务台」）；右侧状态汇总 #status（格式「N 项运行中 · N 项待接管」，待接管为 0 时不显示后半段，aria-live="polite"）、时钟 #clock（HH:MM 24 小时制，优先用 /api/tasks 返回的 tz）、开始按钮或最小化按钮。保留底部或顶部系统栏的视觉语言（--bar:51px）。
3) 任务列表 #tasks（核心）：
   - 每个任务卡展示：状态徽标 .badge（英文状态词 + 中文语义，例如 `waiting · 待批准`，颜色按状态区分：waiting/manual 用 --warning，running 用 --accent，其余 --muted/--sage）、标题 label、任务说明 goal/prompt（可多行截断但需可读，不要整段压暗）、四步步骤条 .steps + .step（批准 → AI 执行 → 等你确认 → 完成；当前步高亮、已完成步实色稍弱、未开始步仍保持可读不透明度不要过低：.step.todo 别低于 0.7）、允许读取（scopes.join(' · ') 或 —）、保存位置（results_dir）、步骤进度与耗时（stage/stage_total 或 step + elapsed_sec，如 12s）。
   - 任务卡动作区：严格按 actions 数组顺序渲染按钮，文案按下表：approve→「批准并开始」；takeover→「我来接管」；handback→「交还 AI 继续」；pause→「暂停」；resume→「继续执行」；complete→「标记完成」；stop→「停止」。按钮点击调用 POST /api/ctl {task_id, op}，期间 disabled 并显示「处理中…」；成功立刻刷新任务列表；失败在卡内展示 error 原文并恢复可点。另外可在 done/cancelled 或有结果时提供「查看结果」按钮（打开结果视图并加载该任务结果）。stop 按钮如对浏览器类任务（kind==='browser'）建议加二次确认或至少提示「已发生的网站操作不可撤销」。
   - 待批准卡（state==='waiting' 且 approval.state==='pending'）：用琥珀色左边线/标识强调「需要你批准」；展示 approval.scopes（允许读取范围）、过期时间/剩余倒计时（基于 approval.expires_at，到点变「已过期」且不显示批准按钮——后端 actions 会自己把它从 pending 变 expired）。主按钮「批准并开始」（actions 里有 approve 才显示）、次按钮「停止」。
   - 接管卡（state==='waiting' 且 has_handoff，或 state==='manual'）：标题「浏览器 · 等你接管」（waiting）或「浏览器 · 你在操作」（manual）；显示域名 handoff.tab_origin（缺失显示「(未知域名)」），不要把域名做成可点击链接；waiting 时提示「AI 停在需要人确认的页面，处理完点下面继续」；manual 时提示「AI 已停手，交还后继续」；按钮按 actions 渲染（takeover→「我来接管」；handback→「交还 AI 继续」；stop→「停止」）。
   - 空态 #empty「还没有任务」；过期/失败提示要清楚；刷新轮询 GET /api/tasks（每 1–2 秒；用请求序号防旧响应覆盖新状态，参考现有 docsSeq 写法；胶囊态/页面隐藏时可降频到 5s）。
4) 结果区 / 项目资料（#docs 视图）：
   - 刷新 #docs-task 显示当前任务 id；用 /api/results 或 /api/task?id= 拉结果，空态与文件列表严格互斥（见硬约束 8）。
   - 每个文件：`<name> · <size> 字节`，文本（txt/md/log/csv/json 等）≤8KB 直接 <pre> 展示；更大或其它类型用带 X-Ai-Token 的 fetch 调 /api/result_file?task_id=&name= 取 blob：图片显示缩略图/预览，文本显示可滚动内容，其它给「下载」按钮（a[download] + createObjectURL）；每次切换任务/刷新后释放旧的 blob URL。
   - 若实现了任务详情，可展示 /api/task?id= 的 history（时间线：action/from/to/actor/时间）、log_tail（日志折叠区）与 results 清单。
   - 用户点任务「查看结果」时切到结果视图并显示该任务；自动刷新时若当前无选中任务则跟随最近有结果的任务。
5) 开始菜单（#startmenu，默认 hidden）：
   - 打开方式：点击 #start-btn 调用 toggleStart()（全局函数必须叫 toggleStart(show)：show===undefined 时切换，否则显示/隐藏；内部设 #startmenu.hidden，重算 #sm-more，聚焦 #sm-input）；#start-btn 点击要 stopPropagation 防止被 document 点击关掉；菜单打开时 body 可加 class `start-on` 但不得用 opacity 压暗正文。
   - 搜索框 #sm-input：placeholder 含「搜索应用、文件…」，输入即防抖（约 200ms）调 /api/search?q= 并在 #sm-results 展示「应用」「文件」两组结果（.sm-row），键盘 ↑↓ 移动、Enter 执行（应用→launch；文件→显示路径/提示）、Esc 关闭/清空；无结果展示「没有匹配项」。
   - 应用区 #sm-apps：数据来自 /api/apps，按「办公 / 创作 / 系统」分组（.sm-cat 组标题，.sm-grid 内每个按钮 .sm-app，含图标 .sm-ico、名称 .sm-name；图标用 /api/icon fetch→blob，失败保留首字母）。面板高度有限时必须 overflow-y:auto 滚动且把滚动区裁在整行边界（不要切半行图标），当有磁贴超出可视高度时 #sm-more 显示「还有 N 个 · 滚动查看 ↓」否则 hidden。点击磁贴 → POST /api/launch {id}，成功可关菜单并在状态行显示「已启动 xxx」，失败在 #ai-state 显示原因（APP_NOT_FOUND / BINARY_NOT_INSTALLED）。若 /api/apps 中没有任何「办公」类应用，可像现有实现一样展示三个非按钮感的占位（文档/表格/演示）并绑定 ArtCraft Launcher（id 以 /api/apps 实际返回为准；没有该应用就不要造假）。
   - 「跟 AI 说」区：#ai-input 输入框 + #ai-state 状态行。Enter 提交 POST /api/task_new {prompt, scopes, kind}（默认 kind 可让用户选：文件/浏览器/终端等，默认 browser；scopes 可用逗号/换行分隔的可选输入，空则不传）。提交中禁用输入并显示「提交中…」；成功清空输入、显示「已提交：<task_id>」、立即刷新任务列表；失败显示 error 原文。
   - 菜单打开时按 Esc 关闭并把焦点还给 #start-btn。
6) 系统视图：调 /api/system 展示：主机名/型号、内核、CPU 型号/核心数/负载、内存（已用/总量，可用项）、磁盘（若字段存在）、温度/电池（有才显示）、电源模式（active/ambient/deep_idle → 中文）、合页策略 lid_policy、网络 links（名称/类型/是否在线）。全部只读；打开时加载 + 10s 刷新；加载失败给可读提示不白屏。
7) 远程接入视图/卡片：/api/pair 展示 url 与 6 位配对码（每 30s 刷新；过期自动换新）；/api/mcp 展示 line（点击复制到剪贴板，并有「已复制」反馈；复制不可用时提示手动选择）与 qr_svg（仅当字符串以 <svg 开头才 innerHTML 插入，否则忽略）；标注这是本机屏幕敏感信息、不要外传。
8) 待机看板 #ambient：默认隐藏。空闲 3 分钟（default 180s）且当前 running===0 时显示；显示大号「运行中」数字（#amb-running）、「待接管」数字（#amb-waiting，琥珀色 --warning）、时钟与可选配对/MCP 行；绝不显示任务标题/文件名/域名/URL。任何键鼠交互或 Esc/B 唤醒并重启计时；有 running 任务时不进入看板。首屏（?desktop=1）必须是桌面不是看板（demo 首屏截的是桌面）。
9) 键盘与无障碍：Alt+K 任意时刻打开开始菜单并聚焦 #sm-input（阻止默认行为）；Esc 按层级关闭（候选条 → 菜单/浮层 → 待机）；菜单内 ↑↓/Enter；Tab 焦点在浮层内合理循环，关闭后焦点归还触发控件（找不到就回落到 #sm-input 或 #start-btn）；:focus-visible 用 2px #3d6b54 outline，offset 2px；图标按钮有 aria-label；状态汇总 aria-live="polite"；按钮语义用 <button type="button">；不要阻止普通打字。
10) 业务空间画面（可选，P1）：保留 <canvas id="screen" hidden>；若实现，用 window.__BR__{port,token} + /api/spaces 取 space + fetch(`http://127.0.0.1:${__BR__.port}/frame?space=...`, {headers:{'X-Br-Token': __BR__.token}}) 画帧（约 4fps，失败/被驱逐静默重试）；S 键切换（仅不在输入框内时生效）；不实现也可，但 #screen 元素和 hidden 行为要保留、不要影响六幕自动化。

P1（尽量打磨）：
- 视觉体系：卡片留白、圆角 15px、1px --line 描边、--shadow 浮层投影；状态色克制有语义；标题与正文层次清楚；数字用 font-variant-numeric: tabular-nums；所有交互有 :hover/:focus-visible/:disabled 态；按钮不要全堆成一排，用主/次/危险分级。
- 响应式：宽度 <600 胶囊态；≥600 面板态（约 900×620）。内容区内部滚动，不出现整页滚动条/横向滚动；360px 宽也能用；中文长文本换行自然、不溢出。
- 任务视图可加筛选（全部 / 运行中 / 待处理）与搜索，但不得隐藏六幕断言依赖的任务内容。
- 结果视图可做文件卡片（图标、大小、预览、下载）与任务切换下拉。
- 轮询节流：页面隐藏（document.hidden）时降频；错误时指数退避但不停止重试。

P2（可选）：设置浮层（只读信息即可，不要伪造保存接口）。

【输出格式（必须严格遵守）】
只输出三个文件的完整内容，形如：
===== FILE: os-image/ui/index.html =====
（完整 HTML，不省略任何行）
===== FILE: os-image/ui/app.css =====
（完整 CSS）
===== FILE: os-image/ui/app.js =====
（完整 JS，'use strict'; 开头，普通 script，无 import/export）
最后附不超过 12 行的变更摘要。
要求：不要占位符、不要 TODO、不要省略号、不要"其余保持不变"；必须是可以直接覆盖保存就运行的完整源码。注释用中文，简洁解释关键决定（尤其 token 处理、IME 候选条、可读性约束、actions 渲染、轮询竞态保护）。

【提交前自检清单（请逐条确认后再输出）】
[ ] index.html 保留 window.__AI_TOKEN__ / window.__BR__ 注入脚本；app.js 首屏取 token 存 sessionStorage 并 delete window.__AI_TOKEN__；所有请求带 X-Ai-Token；无 token 出现在 URL/DOM。
[ ] 按钮完全来自任务对象的 actions 数组，调用 POST /api/ctl；approve/takeover/handback 不传令牌。
[ ] 六幕断言文本全部能出现：waiting、DEMO_ORDER、等你确认、manual、你在操作、交还 AI 继续、running、done、result.txt、41 字节；.badge/.step/#status/#tasks/#docs/#docs-empty/#empty/#startmenu/#start-btn/#sm-input/#sm-apps/.sm-app/#sm-more/#ai-input/#ime-bar/#capsule/#ambient 等 ID/class 全部存在。
[ ] window.toggleStart(false) 可调用并真的隐藏 #startmenu；#sm-input 一次点击即可打字；键入字母出现 ≥3 个含汉字的候选、按 1 上屏。
[ ] 可读性：无 opacity/filter/混合模式压暗正文；所有 [hidden] 强制 display:none !important；无未结束动画；对比度达标；CSS 变量名齐全。
[ ] 结果区空态与文件列表互斥；文件大小显示为「N 字节」。
[ ] 无外链资源、无 eval/new Function、无框架、无第三方代码；只输出三个文件。
```

---

## 提示词 B（迭代修 bug 时用，把 <粘贴报错> 换成真实输出）

```text
这是我用你上一版前端跑 QEMU 六幕回归时的失败输出（逐字）：

<粘贴 demo-flow.sh 的失败片段 / 断言输出 / 截图描述>

请只做必要修复，保持其他部分不变；输出修改后的三个文件完整内容（格式同上：===== FILE: os-image/ui/index.html ===== 等），并在最后用 3–8 行说明根因与改动。注意仍然必须满足原提示词里的全部硬约束（不得用 opacity 遮罩、[hidden] 必须 display:none !important、不得依赖新增静态文件或后端改动）。
```
