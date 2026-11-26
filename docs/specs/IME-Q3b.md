# Q3b：中文输入法（sway + fcitx5 + Chromium）卡在哪一层

**日期**：2026-11-26　**耗时**：约 30 分钟（到点停止）　**结论**：**未打通**，卡在 **fcitx5 的 pinyin 引擎没有加载**（不是 Chromium，也不是合成器）。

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
