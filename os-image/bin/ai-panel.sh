#!/bin/bash
# ai-panel.sh —— 桌面面板（Chromium 浮动窗口）的开合。
#
# 几何的唯一实现就在这里：
#   ai-fused 的 POST /api/panel、F1 / Super 快捷键、演示脚本，全都调这个脚本。
#   用法：ai-panel.sh toggle|expand|collapse   →  stdout 一行 JSON {ok,op,rect,swaymsg}
#
# 四步顺序固定，不能乱（2026-11-26 Chief 定）：
#   collapse: fullscreen disable → floating enable → resize set 420 64 → move absolute position 848 728
#   expand  : fullscreen disable → floating enable → resize set 900 620 → move position center → focus
#
# 为什么必须先 `fullscreen disable`：全屏态下 `resize set` 完全无效（窗口保持 1280×800），
# 这正是第一幕「胶囊总是 420×64 不出来」的病根；而 `move absolute position` 以及
# `resize set` 都只对浮动窗口生效，所以 `floating enable` 也不能省。
set -u
OP="${1:-toggle}"
STATE_FILE=/tmp/ai-panel.state   # ai-shell 与 root 都要读写，放 /tmp
export XDG_RUNTIME_DIR=/run/ai-shell

S=$(ls /run/ai-shell/sway-ipc.*.sock 2>/dev/null | head -1)
if [ -z "${S:-}" ]; then
  printf '{"ok":false,"error":"NO_SWAY_SOCKET"}\n'
  exit 3
fi

CUR=$(tr -dc 'a-z' < "$STATE_FILE" 2>/dev/null || true)
case "$OP" in
  toggle) if [ "${CUR:-}" = "expand" ]; then OP=collapse; else OP=expand; fi ;;
  expand|collapse) : ;;
  *) printf '{"ok":false,"error":"op must be expand|collapse|toggle"}\n'; exit 2 ;;
esac

if [ "$OP" = "expand" ]; then
  CMD='[app_id="chrome-.*"] fullscreen disable, floating enable, border none, resize set 900 620, move position center, focus'
else
  CMD='[app_id="chrome-.*"] fullscreen disable, floating enable, border none, resize set 420 64, move absolute position 848 728'
fi

OUT=$(SWAYSOCK=$S swaymsg -t command "$CMD" 2>&1)
RC=$?

# 判据从「像素猜」改成「sway 树里的真实矩形」：rect.w/h + 是否浮动 是硬事实。
# 面板窗口的 app_id 形如 chrome-127.0.0.1__-Default，用前缀 chrome- 认。
# 注意 sway 1.9 的 get_tree 容器里**没有** "floating" 布尔字段：浮动窗口的 type 是
# "floating_con" 且挂在 floating_nodes 下面，所以要靠「下潜路径」判断（第一版写成
# n.get("floating") 得到 false，把好好的浮动窗口判成不浮动）。
PROBE=$(cat <<'PY'
import json, sys
def hit(n, floating):
    if str(n.get("app_id") or "").startswith("chrome-"):
        return n, floating or n.get("type") == "floating_con"
    for key in ("nodes", "floating_nodes"):
        for c in n.get(key) or []:
            r = hit(c, floating or key == "floating_nodes")
            if r:
                return r
    return None
try:
    t = json.load(sys.stdin)
except Exception:
    print("null"); sys.exit(0)
found = hit(t, False)
if not found:
    print("null"); sys.exit(0)
n, is_float = found
r = n.get("rect") or {}
print(json.dumps({"x": r.get("x"), "y": r.get("y"), "w": r.get("width"), "h": r.get("height"),
                  "floating": bool(is_float), "type": n.get("type"),
                  "fullscreen": n.get("fullscreen_mode") or 0}))
PY
)
RECT=$(SWAYSOCK=$S swaymsg -t get_tree 2>/dev/null | python3 -c "$PROBE" 2>/dev/null)
[ -n "${RECT:-}" ] || RECT=null

if [ "$RC" -eq 0 ]; then printf '%s' "$OP" > "$STATE_FILE" 2>/dev/null || true; fi

python3 - "$OUT" "$OP" "$RECT" "$RC" <<'PY'
import json, sys
out, op, rect, rc = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
try:
    r = json.loads(rect)
except Exception:
    r = None
print(json.dumps({"ok": rc == 0, "op": op, "swaymsg": out.strip(), "rect": r}, ensure_ascii=False))
PY
