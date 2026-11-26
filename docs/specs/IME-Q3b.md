# Q3b：中文输入法（sway + fcitx5 + Chromium）卡在哪一层

> **历史记录（多轮排查过程）。最终结论已改写为「已解决」，见 [`docs/OPEN-QUESTIONS.md`](../OPEN-QUESTIONS.md) Q3b：**
> 根因是①kiosk 缺 `--enable-features=WaylandTextInputV3`、②上下文当前输入法是 `keyboard-us`（需会话内
> `fcitx5-remote -s pinyin`）、③取证时 QMP 第一发按键丢失；合成器 → fcitx5 的激活链路从未断。
> 本文下面「未打通 / 卡在 pinyin 引擎没加载」是当时那一轮（30 分钟到点）的中间结论，已被推翻，保留作留档。

**日期**：2026-11-26　**耗时**：约 30 分钟（到点停止）　**当时结论（已作废）**：**未打通**，卡在 **fcitx5 的 pinyin 引擎没有加载**（不是 Chromium，也不是合成器）。

## 一、已经排除的层（有原始证据）

**合成器（sway 1.9 / wlroots / pixman + seatd）——没问题。**
```
zwp_text_input_manager_v3       version 1
zwp_input_method_manager_v2     version 1
zwp_virtual_keyboard_manager_v1 version 1
```

**Chromium 客户端——没问题，它确实创建了 text-input 对象并请求弹出输入面板。**
启动参数：
```
--ozone-platform=wayland --enable-wayland-ime --enable-features=WaylandTextInputV3
--enable-logging=stderr --v=1
GTK_IM_MODULE=fcitx QT_IM_MODULE=fcitx XMODIFIERS=@im=fcitx INPUT_METHOD=fcitx
```
日志（Chromium 131，`/tmp/chrome-ime.log`）：
```
[1566:1566:1126/070931.135592:VERBOSE1:zwp_text_input_wrapper_v3.cc(173)] ShowInputPanel
```
`ShowInputPanel` 只在客户端真的拿到 `zwp_text_input_v3` 对象、且会话被激活后才出现。**这一行就是「Chromium 有向合成器 create text input 对象」的直接证据。**

**sway → fcitx5 的 IM 通道——通，fcitx5 收到了激活事件。**
`/tmp/fcitx5.log`：
```
[2458735.214] -> zwp_input_method_manager_v2@6.get_input_method(wl_seat@14, new id zwp_input_method_v2@17)
[2474123.551] zwp_input_method_v2@17.activate()
D waylandimserverv2.cpp:134] ACTIVATE
D waylandimserverv2.cpp:210] TEXTCHANGECAUSE:00
```

## 二、真正的卡点：pinyin 引擎没加载

`fcitx5` 起来后实际加载的 addon 名单（`grep "Loaded addon"`）：
```
wayland xcb quickphrase imselector keyboard clipboard waylandim unicode pinyinhelper dbus
dbusfrontend fcitx4frontend ibusfrontend xim kimpanel virtualkeyboard classicui
notificationitem notifications
```
**列表里没有 `pinyin`**（只有 `pinyinhelper` 这个辅助插件）。

于是：
```
$ fcitx5-remote -n      → keyboard-us
$ fcitx5-remote -s pinyin
$ fcitx5-remote -n      → keyboard-us      # 切不过去，且不报错
$ fcitx5-remote         → 2                # active，但当前 IM 是 keyboard-us
```
`keyboard-us` 的行为就是**把按键原样透传**，所以打 `nihao` 上屏的是拉丁字母 `nihao`（截图 `run/ime/ime-committed.png`：输入框里是 `nihao`、带拼写红波浪线），候选面板也不会出现——这解释了此前「fcitx5 起来了、候选能出，但字进页面是英文」的全部现象。

插件本身没坏：
```
/usr/lib/x86_64-linux-gnu/fcitx5/libpinyin.so     存在
/usr/share/fcitx5/addon/pinyin.conf               Library=libpinyin
ldd libpinyin.so | grep "not found"               无缺依赖
dpkg -l | grep -c fcitx5-chinese-addons           3（已装）
```
`fcitx5` 日志里没有 pinyin 加载失败的报错，只有 portal 噪声：
```
E portalsettingmonitor.cpp:115] DBus call error: org.freedesktop.DBus.Error.ServiceUnknown
  The name org.freedesktop.portal.Desktop was not provided by any .service files
```

## 三、过程中修掉的一个真 bug（值得进镜像）

`ai-shell` 的 `HOME=/var/lib/ai-shell`，但历史上 fcitx5 的 `profile` 被写到了 `/home/ai-shell/.config/fcitx5/`。**配置写错目录 → fcitx5 用默认 `keyboard-us`**。本轮已把 `profile`（`DefaultIM=pinyin`）和 `config` 写到 `/var/lib/ai-shell/.config/fcitx5/`，重启后 `fcitx5-remote -n` 仍然回 `keyboard-us`，问题不在这条，但这条必须修，否则任何 IME 配置都不生效。

另外 `fcitx5-remote` 早期报 `Failed to create dbus connection`，是因为 fcitx5 用 `dbus-run-session` 起在私有总线上、而 `fcitx5-remote` 在总线外。改用显式 `dbus-daemon --session --fork --print-address` 并把 `DBUS_SESSION_BUS_ADDRESS` 传给 fcitx5 与其客户端后，dbus 通信正常。

## 四、结论与下一步

- **不是 Chromium 的问题**：`ShowInputPanel` 已经出现，客户端侧 `text-input-v3` 正常。
- **不是合成器的问题**：sway 三协议齐全，且 fcitx5 收到了 `activate()`。
- **卡在 fcitx5 的引擎装载/选择**：`pinyin` addon 没进 loaded 列表，`-s pinyin` 静默失败，于是停在 `keyboard-us` 透传。

下一步（**超出本次 30 分钟，未做**）：
1. 直接看 fcitx5 启动时对 `libpinyin.so` 的 dlopen 结果（`--verbose '*=5'` 下找 `addonmanager` 里对 pinyin 的 `loadAddon` 记录），确认是被依赖判定拒绝还是被 profile 覆盖。
2. 试 `fcitx5 -u`（`--ui` 分离）与 `fcitx5 --replace -d` 组合；或把 `pinyin` 显式写进 `[Addon/pinyin] Enabled=True`。
3. 若确认 fcitx5 在无 systemd/portal 的精简系统上装不上引擎，则中文输入走**自研前端**（WebKitGTK 或自绘候选窗），而不是继续在 fcitx5 里打转。

**给用户的可自装说明**：中文输入法在 Linux 上本来就能自己装（`apt install fcitx5 fcitx5-chinese-addons`，我们镜像已内置这两个包、`libpinyin.so` 也在），当前缺的是 `pinyin` 引擎与 fcitx5 的绑定，不是缺软件包。

## 五、第二刀（15 分钟，Chief 指的四条）结果

**1) addon 状态缓存 —— 不存在，不是它。**
```
$ ls ~/.config/fcitx5/addon-state.conf   → no addon-state.conf
$ ls /var/lib/fcitx5/                    → 不存在
```
删掉（本来没有）后重启，`pinyin` 仍未被加载。

**2) addon 目录与 soname —— 正常。**
```
/usr/share/fcitx5/addon/pinyin.conf      → Library=libpinyin（在扫描目录里）
ldconfig -p | grep libIMEPinyin          → /lib/.../libIMEPinyin.so.0 存在
libpinyin.so                             → 452792 B，ldd 无 missing
fcitx5-diagnose                          → 存在但输出被 dbus/portal 噪声打断，未给出 addon 目录段
```

**3) debug 日志（`FCITX_LOG_LEVEL=debug` + `--verbose '*=5'`）——关键，pinyin 从未被请求加载。**
```
Loaded addon: wayland xcb quickphrase imselector keyboard clipboard waylandim unicode
              pinyinhelper dbus dbusfrontend fcitx4frontend ibusfrontend xim kimpanel
              virtualkeyboard classicui notificationitem notifications
```
`grep loadAddon` 里出现了 wayland/xcb/quickphrase/pinyinhelper/dbus/...，**唯独没有 `pinyin`**——addonmanager 根本没被要求加载它，所以不存在「dlopen 失败」。
清单可解释：`pinyin.conf` 是 `OnDemand=True`、依赖 `punctuation:5.1.3`，而 `punctuation` 也是 `OnDemand=True`，两者都只在「某个 IM 被请求」时才装载。

**4) 真正的原因（这一刀新发现，比上一刀更靠近根）**：
fcitx5 启动后把 `~/.config/fcitx5/profile` **改写成只有 keyboard-us**：
```
[Groups/0]
Name=Default
Default Layout=us
DefaultIM=keyboard-us      ← 我们写的 DefaultIM=pinyin 被覆盖
[Groups/0/Items/0]
Name=keyboard-us           ← Items 里只有 keyboard-us，pinyin 条目被丢掉
```
也就是说：写进 profile 的 `pinyin` 两侧都不成立——启动时没被当成要加载的 IM，运行中又因为 `fcitx5-remote -n` 返回空（`rc=0` 但无输出）、`-s pinyin` 同样 `rc=0` 不生效，无法把 IM 列表拉回来。这是一个**自我强化的循环**：addon 没请求 → IM 列表只有 keyboard-us → 保存 profile 又只写 keyboard-us → 下次启动仍然没有 pinyin。

**未做（超时）**：`fcitx5-table-extra`（五笔/码表）与 `ibus-libpinyin` 两条兜底。判断：码表方案同样走「IM 被请求才加载」的路径，可能撞同一个循环；ibus 在 sway 下需要 `zwp_input_method_v2` 支持（ibus 1.5.x 的 wayland 输入法支持依赖桌面环境），风险与 fcitx5 同级。

**下一步（第三刀，需重新授权）**：不经 profile，直接用 fcitx5 的 D-Bus `SetCurrentIM`/`fcitx5-remote -s` 之外的方式（`fcitx5 --replace -d` 配合预置 `DefaultIM` 后立刻冻结 profile 权限 `chmod 444`）把 pinyin 钉住，验证 addon 是否被请求；或直接改用 `fcitx5-table-extra` 的码表引擎做最小验证。
