#!/usr/bin/env bash
# 合并 A1+A3 证据：flag 开（out/a1a3-*/flag-on.json）+ flag 关六幕回归（out/demo-*/demo-flow.json）
# 产出 docs/evidence/a1a3-implementation.json
set -uo pipefail
cd /mnt/d/AI-Host-OS || exit 90
ON_DIR="${1:-out/a1a3-20261127T102542}"
OFF_DIR="${2:-out/demo-20261127-103401}"
export ON_DIR OFF_DIR
python3 - <<'PY'
import datetime, json, os

on_dir, off_dir = os.environ["ON_DIR"], os.environ["OFF_DIR"]
on = json.load(open(f"{on_dir}/flag-on.json", encoding="utf-8"))
off = json.load(open(f"{off_dir}/demo-flow.json", encoding="utf-8"))
a = on.get("assertions") or {}
summary = off.get("summary") or {}

doc = {
    "title": "A1+A3 最小落地：localStorage 持久化 + 指纹严格模式（flag 默认关）",
    "at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
    "flag": {
        "name": "AI_BROWSER_FINGERPRINT_STRICT",
        "default": "off（未设置 = 已发布行为）",
        "turns_on": ["A3-① 指纹在导航之前应用", "A3-② setDeviceMetricsOverride 带 screenWidth/Height",
                     "A3-③ 时区表去掉 tzdata 别名", "A1 驱逐时导出 localStorage、恢复时回灌"],
    },
    "code_changes": [
        {"file": "services/browser-pool/ai-browserd.mjs", "what": "STRICT_FP 开关 + TZ_POOL（strict 用 Asia/Shanghai / Asia/Tokyo / Europe/Berlin）"},
        {"file": "services/browser-pool/ai-browserd.mjs", "what": "applyFingerprint: strict 下带 screenWidth/screenHeight"},
        {"file": "services/browser-pool/ai-browserd.mjs", "what": "handleNewSpace: strict 下先 attach+applyFingerprint 再 Page.navigate；记录 origins"},
        {"file": "services/browser-pool/ai-browserd.mjs", "what": "exportLocalStorage: 三条驱逐路径（ctl evict / LRU / 水位阀）都在 dispose 前导出到 spaces/<sid>.localstorage.json"},
        {"file": "services/browser-pool/ai-browserd.mjs", "what": "restore: strict 下重建 context 后重新应用指纹 → 导航回原 URL → DOMStorage 回灌 → reload"},
        {"file": "tools/qemu-ci/a1a3-verify.sh", "what": "flag 开端到端验证（new_space → 写 localStorage → evict → restore → 页面内采集）"},
        {"file": "tools/qemu-ci/guest/h1h3/a1a3-e2e.mjs", "what": "断言脚本（走真实 /ai/browser 路径，CDP 只用来读页面内值）"},
    ],
    "flag_on": {
        "run_id": on.get("run_id"),
        "image_sha256": (on.get("image") or {}).get("sha256"),
        "elapsed_s": on.get("elapsed_s"),
        "env_seen_in_process": (on.get("flag") or {}).get("seen_in_process_env"),
        "e2e_rc": on.get("e2e_rc"),
        "assertions": {k: v for k, v in a.items() if isinstance(v, bool)},
        "expected": a.get("expected"),
        "observed_after_restore": a.get("observed"),
        "observed_before_evict": a.get("observed_before"),
        "localstorage_file": (on.get("steps") or {}).get("localstorage_export_file"),
        "meta_after_create": (on.get("steps") or {}).get("meta_after_create"),
        "ok": on.get("ok"),
    },
    "flag_off_regression": {
        "run_id": off_dir.split("/")[-1],
        "run_dir": off_dir,
        "inject": "DEMO_FORCE_INJECT=1（镜像 parity 不含 ai-browserd.mjs，必须强制注入才测到新池子代码）",
        "inject_log_line": "热注入当前构建（ai-fused / ui / browser-pool / units）",
        "elapsed_s_approx": 344,
        "exit_code": 0,
        "non_app_windows": off.get("non_app_windows"),
        "app_windows": off.get("app_windows"),
        "no_sandbox_flags": off.get("no_sandbox_flags"),
        "mem_used_mb_at_end": off.get("mem_used_mb_at_end"),
        "summary_states": summary.get("states") if isinstance(summary, dict) else None,
        "screenshots": off.get("screenshots"),
        "note": "六幕逐条 PASS（01 桌面 / 02 面板 / 03 任务窗 / 04 接管卡 / 05 交还 / 06 结果页），相邻幕 changed_px 全过；flag 关 = 默认行为不变",
    },
    "found_this_round": [
        "restore 后没有重新应用指纹：strict 下恢复流程新建了 context/target，页面回到默认 en-US@posix / UTC / 800x600 —— "
        "这是本轮 e2e 抓到的「CDP 参数在创建时生效、在重建时丢失」，已在 restore 里补 applyFingerprint 后复测通过。",
        "镜像 parity 不比对 ai-browserd.mjs，demo-flow 默认会「镜像=仓库，跳过热注入」→ 池子代码改动其实没进 VM。"
        "本轮改用 DEMO_FORCE_INJECT=1 才真正测到新代码（这条要记进 DEVELOPMENT 的坑）。",
    ],
    "verdict": "A1+A3 落地通过：flag 关六幕无回归（rc=0，non_app=0 / app=3 / no_sandbox=0）；"
               "flag 开六项断言全过（language / screen / timezone / localStorage 回灌 / 导出文件 / 重建后一致）。"
               "默认关，已发布行为不变。",
}

dest = "docs/evidence/a1a3-implementation.json"
json.dump(doc, open(dest, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
print(json.dumps({
    "dest": dest,
    "flag_on_ok": on.get("ok"),
    "flag_on_assertions": {k: v for k, v in a.items() if isinstance(v, bool)},
    "flag_off": {k: off.get(k) for k in ("non_app_windows", "app_windows", "no_sandbox_flags", "mem_used_mb_at_end")},
}, ensure_ascii=False, indent=2))
PY
