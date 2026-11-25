#!/usr/bin/env python3
"""把 guest 串口日志解析成 metrics.json + summary.md，并按 RFC §1.3 的 KPI 做初步对照。

用法: parse-report.py <run-dir>
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

BOOT_RE = re.compile(
    r"Startup finished in\s+(?:([\d.]+)(ms|s|min)\s+\(firmware\)\s*\+\s*)?"
    r"(?:([\d.]+)(ms|s|min)\s+\(loader\)\s*\+\s*)?"
    r"(?:([\d.]+)(ms|s|min)\s+\(kernel\)\s*\+\s*)?"
    r"([\d.]+)(ms|s|min)\s+\(userspace\)\s*=\s*([\d.]+)(ms|s|min)"
)


def to_seconds(value: str, unit: str) -> float:
    v = float(value)
    return {"ms": v / 1000.0, "s": v, "min": v * 60.0}[unit]


def parse_sections(text: str) -> dict[str, list[str]]:
    """把 ===AI_CI_REPORT_BEGIN=== ... END 之间按 '## name' 切段。"""
    m = re.search(r"===AI_CI_REPORT_BEGIN===(.*?)===AI_CI_REPORT_END===", text, re.S)
    if not m:
        return {}
    body = m.group(1)
    sections: dict[str, list[str]] = {}
    current = "_preamble"
    sections[current] = []
    for raw_line in body.splitlines():
        # 串口日志带内核前缀 "[   91.71] collect.sh[314]: "
        line = re.sub(r"^\[\s*[\d.]+\]\s+\S+:\s?", "", raw_line).rstrip()
        if line.startswith("## "):
            current = line[3:].strip()
            sections.setdefault(current, [])
        else:
            sections.setdefault(current, []).append(line)
    return sections


def parse_first_json(s: str):
    """从一行里取第一个 JSON 对象；容忍行尾混入的噪声（serial 前缀/多余字符）。"""
    brace = s.find("{")
    if brace < 0:
        return None
    try:
        obj, _ = json.JSONDecoder().raw_decode(s[brace:])
        return obj if isinstance(obj, dict) else None
    except json.JSONDecodeError:
        return None


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    run_dir = Path(sys.argv[1])
    serial = run_dir / "serial.log"
    if not serial.exists():
        print(f"缺少 {serial}", file=sys.stderr)
        return 1
    text = serial.read_text(encoding="utf-8", errors="replace")
    # 全量行：用于不依赖 section 的 KEY=VALUE 解析（btrfs 等）
    lines = text.splitlines()
    sec = parse_sections(text)

    metrics: dict = {"run_id": run_dir.name}

    meta_path = run_dir / "qemu-meta.json"
    if meta_path.exists():
        metrics.update(json.loads(meta_path.read_text()))

    # ---- boot ----
    boot_raw = " ".join(sec.get("systemd-analyze", [])).strip()
    bm = BOOT_RE.search(" ".join(sec.get("systemd-analyze", [])))
    boot = {"raw": boot_raw}
    if bm:
        for idx, key in enumerate(("firmware", "loader", "kernel")):
            v, u = bm.group(idx * 2 + 1), bm.group(idx * 2 + 2)
            boot[f"{key}_s"] = round(to_seconds(v, u), 3) if v else None
        boot["userspace_s"] = round(to_seconds(bm.group(7), bm.group(8)), 3)
        boot["total_s"] = round(to_seconds(bm.group(9), bm.group(10)), 3)
    metrics["boot"] = boot

    # ---- memory ----
    def parse_free(section_name: str) -> dict:
        out = {}
        for line in sec.get(section_name, []):
            if line.startswith("Mem:"):
                nums = line.split()[1:]
                keys = ["total_mb", "used_mb", "free_mb", "shared_mb", "buff_cache_mb", "available_mb"]
                out.update(dict(zip(keys, (int(x) for x in nums[:6]))))
            elif line.startswith("Swap:"):
                nums = line.split()[1:]
                out["swap_total_mb"] = int(nums[0])
                out["swap_used_mb"] = int(nums[1])
        return out

    mem = parse_free("free -m (idle, udev 已 settle)")
    mem_boot = parse_free("free -m (baseline, 空载)")
    mem_after = parse_free("free -m (after agent probe)")
    if not mem:
        mem = mem_boot
    metrics["memory"] = mem
    metrics["memory_at_boot"] = mem_boot
    metrics["memory_after_probe"] = mem_after

    # ---- journal ----
    for line in sec.get("journald errors (this boot, priority<=err)", []):
        if line.startswith("journal_err_lines="):
            metrics["journal_err_lines"] = int(line.split("=", 1)[1])
    jlines = [ln for ln in sec.get("journald errors (this boot, priority<=err)", [])
              if ln.strip() and not ln.startswith("journal_err_lines=")
              and not re.fullmatch(r"-{5,}", ln.strip())]
    metrics["journal_err_sample"] = jlines[:10]

    # ---- firmware / efi ----
    fw = {}
    for line in sec.get("firmware / efi", []):
        if "=" in line:
            k, v = line.split("=", 1)
            fw[k.strip()] = v.strip()
    metrics["firmware"] = fw

    # ---- failed units ----
    failed = []
    for ln in sec.get("failed units", []):
        s = ln.strip()
        if not s or re.fullmatch(r"-{5,}", s) or s.startswith("0 loaded"):
            continue
        failed.append(s)
    metrics["failed_units"] = failed

    # ---- slices ----
    slices = {}
    for line in sec.get("memory cgroup limits", []):
        mm = re.match(r"^(\S+)\s+max=(\S+)\s+current=(\S+)", line.strip())
        if mm:
            slices[mm.group(1)] = {"max": mm.group(2), "current": mm.group(3)}
    metrics["slices"] = slices

    # ---- /ai FUSE 输出：原样落盘，交给 schema 校验 ----
    def extract_json(section_name: str):
        lines = sec.get(section_name, [])
        text = "\n".join(lines)
        start, end = text.find("{"), text.rfind("}")
        if start < 0 or end < 0 or end < start:
            return None
        try:
            return json.loads(text[start:end + 1])
        except json.JSONDecodeError:
            return None

    ai_info = extract_json("/ai system info (FUSE)")
    ai_summary = extract_json("/ai tasks summary (FUSE)")
    if ai_info is not None:
        (run_dir / "ai-system-info.json").write_text(
            json.dumps(ai_info, ensure_ascii=False, indent=2), encoding="utf-8")
    if ai_summary is not None:
        (run_dir / "ai-tasks-summary.json").write_text(
            json.dumps(ai_summary, ensure_ascii=False, indent=2), encoding="utf-8")

    mount_lines = [ln for ln in sec.get("/ai virtual tree (ai-fused 挂载后)", [])]
    fused_active = next((ln.split("=", 1)[1] for ln in mount_lines
                         if ln.startswith("ai_fused_active=")), "unknown")
    metrics["ai_fused"] = {
        "service_active": fused_active,
        "mount_present": any(" on /ai " in ln for ln in mount_lines),
        "info_ok": ai_info is not None,
        "summary_ok": ai_summary is not None,
        "hostname": (ai_info or {}).get("host", {}).get("hostname"),
        "kernel": (ai_info or {}).get("kernel"),
        "mem_total_mb": (ai_info or {}).get("memory", {}).get("total_mb"),
    }

    # ---- /ai 写入拒绝断言 ----
    guard = sec.get("/ai write guard", [])
    metrics["write_denied"] = next(
        (ln.split("=", 1)[1] for ln in guard if ln.startswith("write_denied=")), "MISSING")
    metrics["write_denied_err"] = next(
        (ln.split("=", 1)[1] for ln in guard if ln.startswith("write_denied_err=")), "")

    # ---- 进程级内存拆解 ----
    procs = {}
    for ln in sec.get("process memory (RSS/PSS)", []):
        if ln.startswith("total_pss_mb="):
            metrics["total_pss_mb"] = int(ln.split("=", 1)[1] or 0)
            continue
        m = re.match(
            r"svc=(\S+) pid=(\d+) rss_mb=(\d+) pss_mb=(\d+)(?: cgroup_mb=(\d+))?(?: state=(\S+))?",
            ln.strip())
        if m:
            procs[m.group(1)] = {
                "pid": int(m.group(2)),
                "rss_mb": int(m.group(3)),
                "pss_mb": int(m.group(4)),
                "cgroup_mb": int(m.group(5) or 0),
                "state": m.group(6) or "running",
            }
    metrics["process_memory"] = procs

    # ---- dsh 探针 ----
    dsh: dict = {}
    for ln in sec.get("dsh (DeepSeek Harness) 探针", []):
        if "=" in ln and not ln.startswith("dsh_process_peak_rss_mb="):
            k, v = ln.split("=", 1)
            dsh[k.strip()] = v.strip()
        elif ln.startswith("dsh_process_peak_rss_mb="):
            raw = ln.split("=", 1)[1]
            digits = re.match(r"(\d+)", raw)
            dsh["dsh_process_peak_rss_mb"] = int(digits.group(1)) if digits else None
            dsh["dsh_note"] = raw
    metrics["dsh"] = dsh

    # ---- meminfo 拆解 / top RSS / df / lsmod ----
    meminfo = {}
    for ln in sec.get("meminfo breakdown", []):
        m = re.match(r"^(\w+):_mb=(\d+)$", ln.strip())
        if m:
            meminfo[m.group(1)] = int(m.group(2))
    metrics["meminfo"] = meminfo

    top_rss = []
    for ln in sec.get("memory audit (top RSS)", []):
        m = re.match(r"rss_kb=(\d+) pid=(\d+) name=(\S+)", ln.strip())
        if m:
            top_rss.append({"rss_kb": int(m.group(1)), "pid": int(m.group(2)), "name": m.group(3)})
    metrics["top_rss"] = top_rss

    df_lines = [ln for ln in sec.get("df -h", []) if ln.strip()]
    metrics["df"] = df_lines[:8]
    lsmod_count = next((ln.split("=", 1)[1] for ln in sec.get("lsmod", [])
                        if ln.startswith("module_count=")), None)
    metrics["module_count"] = int(lsmod_count) if lsmod_count and lsmod_count.isdigit() else None

    def pre_kv(name: str):
        # 串口行带时间戳前缀（"[ 169.9] collect.sh[424]: key=v"），所以用正则搜而不是 startswith
        mm = re.search(rf"\b{re.escape(name)}=\s*(\S+)", text)
        return mm.group(1).strip() if mm else None

    _bm = pre_kv("btrfs_mounted")
    _bs = pre_kv("btrfs_subvols") or ""
    _subvols = [x for x in (s.strip() for s in _bs.split(",")) if x]
    _mr = pre_kv("btrfs_metadata_ratio")
    try:
        _ratio = float(_mr) if _mr else None
    except ValueError:
        _ratio = None
    _st = pre_kv("snapshot_total")
    if _st is not None:
        metrics["snapshot_total"] = int(_st) if _st.lstrip("-").isdigit() else 0
        _se = pre_kv("snapshot_exclusive_kb_sum")
        metrics["snapshot_exclusive_kb_sum"] = int(_se) if _se and _se.isdigit() else 0
        _sp = pre_kv("snapshot_prune_audit")
        metrics["snapshot_prune_audit"] = int(_sp) if _sp and _sp.isdigit() else 0
        metrics["snapshot_backend"] = (pre_kv("snapshot_backend") or "").strip('"').split('"')[-1]
    metrics["btrfs"] = {
        "mounted": int(_bm) if _bm and _bm.isdigit() else 0,
        "subvols": _subvols,
        "metadata_ratio": _ratio,
        "ok": bool(_bm and _bm.isdigit() and int(_bm) >= 3 and
                   {"@state", "@work", "@artifacts"}.issubset(set(_subvols))),
    }

    # ---- 结构化字段：mock / dsh_tasks / dsh_supervisor ----
    def kv_section(section: str) -> dict:
        out = {}
        for ln in sec.get(section, []):
            if "=" in ln:
                k, v = ln.split("=", 1)
                out[k.strip()] = v.strip()
        return out

    probe = kv_section("dsh-daemon supervisor 3 任务演练（按需 fork）")
    probe.update(kv_section("dsh + mock provider 闭环（不引入真 key）"))

    def as_int(key: str):
        v = probe.get(key)
        try:
            return int(float(v))
        except (TypeError, ValueError):
            return None

    metrics["mock_provider"] = {
        "active": probe.get("mock_active", "unknown"),
        "requests_count": as_int("mock_requests_count"),
        "last_tool": probe.get("mock_last_tool") or None,
    }
    metrics["dsh_tasks"] = {
        "total": as_int("dsh_tasks_total"),
        "done": as_int("dsh_tasks_done"),
        "rc_all_zero": (as_int("dsh_tasks_rc_all_zero") or 0) == (as_int("dsh_tasks_total") or -1),
        "avg_sec": float(probe["dsh_tasks_avg_sec"]) if probe.get("dsh_tasks_avg_sec") else None,
        "peak_rss_mb": as_int("dsh_tasks_peak_rss_mb"),
        "results_with_total": probe.get("results_with_total", ""),
    }
    metrics["dsh_supervisor"] = {
        "rss_mb": as_int("dsh_supervisor_rss_mb"),
        "rss_after_mb": as_int("dsh_supervisor_rss_after_mb"),
    }

    # ---- rollback（由 rollback-drill.sh 产出，ci.sh 会 merge 进来）----
    rollback_file = run_dir / "rollback.json"
    if rollback_file.exists():
        try:
            metrics["rollback"] = json.loads(rollback_file.read_text(encoding="utf-8"))
        except json.JSONDecodeError:
            metrics["rollback"] = {"error": "rollback.json 解析失败"}

    # ---- boot slot / grubenv（引导器状态，给回滚断言用）----
    preamble = sec.get("_preamble", [])
    def pre(key: str):
        for ln in preamble:
            if ln.startswith(key + "="):
                return ln.split("=", 1)[1].strip()
        return None

    metrics["boot_slot"] = pre("boot_slot") or None
    metrics["grubenv"] = pre("grubenv") or None
    grub = {}
    for part in (metrics["grubenv"] or "").split():
        if "=" in part:
            k, v = part.split("=", 1)
            grub[k] = v
    metrics["grubenv_vars"] = grub

    # ---- 出网探针 / 浏览器 spike ----
    egress = None
    spike = None
    for ln in sec.get("浏览器内存账 spike（单 Chromium + 裸 CDP）", []):
        s = ln.strip()
        brace = s.find("{")
        if brace < 0:
            continue
        payload = s[brace:]
        try:
            doc = json.loads(payload)
        except json.JSONDecodeError:
            continue
        if "egress_ok" in doc:
            egress = doc
        if "contexts_requested" in doc:
            spike = doc
    metrics["egress"] = egress or {}
    # 兼容别名：Chief 要求 net_probe 也作为结构化字段
    if egress:
        metrics["net_probe"] = {
            "egress_ok": egress.get("egress_ok"),
            "curl_ip": egress.get("curl_ip"),
            "curl_domain": egress.get("curl_domain"),
            "dns_getent": egress.get("dns_getent"),
            "dns_nslookup": egress.get("dns_nslookup"),
            "resolv": egress.get("resolv"),
            "route": egress.get("route"),
        }
    if spike:
        metrics["browser_spike"] = {
            "contexts": spike.get("contexts_created"),
            "per_context_mb": spike.get("per_context_mb"),
            "freeze_saved_mb": spike.get("freeze_saved_mb"),
            "evict_freed_mb": spike.get("evict_freed_mb"),
            "rebuild_ms": spike.get("rebuild_ms"),
            "valid": spike.get("valid", False),
            "sample_url": (spike.get("page_sample") or [{}])[0].get("url"),
            "used_before_spike_mb": spike.get("baseline_used_mb"),
            "used_with_spike_mb": spike.get("used_after_load_mb"),
        }

    # ---- /ai/browser 最小闭环 ----
    for ln in sec.get("/ai/browser 最小闭环（pool → new_space → evict → 再开）", []):
        doc = parse_first_json(ln.strip())
        if doc is not None:
            metrics["browser_chain"] = doc

    # ---- Scale-to-Zero ----
    for ln in sec.get("dsh Scale-to-Zero（3 循环，CI 压缩 idle）", []):
        doc = parse_first_json(ln.strip())
        if doc is not None:
            metrics["dsh_scale_to_zero"] = doc

    # 冷启空载（唯一进 KPI）与热态（仅参考）分开记
    # 稳态最小值优先（guest 在 ≥25s 窗口连采 3 次取最小），避免单次采样抖动造成 KPI 假阴性
    _m = re.search(r"used_idle_min_mb=(\d+)", text)
    if _m:
        metrics["used_cold_idle"] = int(_m.group(1))
        _s = re.search(r"used_idle_samples_mb=([\d,]+)", text)
        if _s:
            metrics["used_idle_samples_mb"] = _s.group(1)
    else:
        metrics["used_cold_idle"] = mem.get("used_mb")
    metrics["used_warm"] = mem_after.get("used_mb")
    sz = metrics.get("dsh_scale_to_zero") or {}
    metrics["after_idle_mb"] = sz.get("after_idle_mb")
    metrics["delta_vs_cold_mb"] = sz.get("delta_vs_cold_mb")

    # ---- uptime ----
    for line in sec.get("boot time (kernel)", []):
        if line.startswith("uptime_sec="):
            metrics["uptime_sec"] = int(line.split("=", 1)[1])
        if line.startswith("btime="):
            metrics["btime"] = line

    # ---- KPI 对照（RFC §1.3，4GB 机）----
    # 机器读的字段一律 ASCII；中文解释放 summary.md / RUN-REPORT.md
    kpi = {}
    boot_total = boot.get("total_s")
    kpi["cold_boot_le_5s"] = {
        "target": "<= 5s (SSD)",
        "actual_s": boot_total,
        "pass": (boot_total is not None and boot_total <= 5.0),
        "note": "measured under QEMU/KVM; firmware+loader not available on this OVMF setup",
    }
    used = mem.get("used_mb")
    kpi["idle_ram_le_280mb"] = {
        "target": "<= 280MB (headless idle, free -m used)",
        "actual_mb": used,
        "pass": (used is not None and used <= 280),
        "note": "baseline sampled before any probe starts; this is the KPI per RFC 1.3",
    }
    # PSS 只做拆解，不进 KPI（口径以 free -m used 为准）
    metrics["kpi"] = kpi
    metrics["kpi_config"] = {"idle_ram_target_mb": 280, "idle_ram_goal_mb": 250}

    (run_dir / "metrics.json").write_text(json.dumps(metrics, ensure_ascii=False, indent=2),
                                          encoding="utf-8")

    # ---- summary.md ----
    bb = metrics["boot"]
    def mark(ok):
        return "PASS" if ok else "FAIL"

    lines = [
        f"# QEMU-CI 运行报告 `{run_dir.name}`",
        "",
        f"- 加速器: `{metrics.get('accel', '?')}`  内存: **{metrics.get('mem_mb', '?')} MB**  vCPU: 2",
        f"- 宿主侧启动到探针就绪: **{metrics.get('wall_to_ready_s', '?')} s**",
        f"- 串口日志: `serial.log`  截屏: `screen.png`  原始命令: `qemu.cmd.txt`",
        "",
        "## 开机耗时（systemd-analyze）",
        "",
        "| 阶段 | 秒 |",
        "| --- | --- |",
        f"| firmware (OVMF) | {bb.get('firmware_s') if bb.get('firmware_s') is not None else '-'} |",
        f"| loader (systemd-boot) | {bb.get('loader_s') if bb.get('loader_s') is not None else '-'} |",
        f"| kernel | {bb.get('kernel_s') if bb.get('kernel_s') is not None else '-'} |",
        f"| userspace (systemd) | {bb.get('userspace_s') if bb.get('userspace_s') is not None else '-'} |",
        f"| **合计** | **{bb.get('total_s') if bb.get('total_s') is not None else '-'}** |",
        "",
        "> firmware / loader 两段在 OVMF + systemd-boot 组合下取不到（efivars 里没有 "
        "`LoaderTimeInitUSec`），因此合计只含 kernel + userspace；宿主侧从 QEMU 启动到探针就绪的"
        f"实际耗时见 `qemu-meta.json`（本次 {metrics.get('wall_to_ready_s', '?')}s，含 3s timer 延迟）。",
        "",
        "## 内存",
        "",
        "| 项 | MB |",
        "| --- | --- |",
        f"| 总内存 | {mem.get('total_mb', '-')} |",
        f"| 已用 | {mem.get('used_mb', '-')} |",
        f"| 可用 | {mem.get('available_mb', '-')} |",
        f"| swap（zram） | {mem.get('swap_used_mb', '-')} / {mem.get('swap_total_mb', '-')} |",
        f"| 探针跑完时已用（含 ai-fused + node） | {mem_after.get('used_mb', '-')} |",
        "",
        "## 健康",
        "",
        f"- journald priority<=err 行数: **{metrics.get('journal_err_lines', '?')}**",
        f"- 失败单元: {', '.join(metrics.get('failed_units') or []) or '无'}",
        "",
        "## cgroups v2 资源树",
        "",
        "| slice | MemoryMax | 当前 |",
        "| --- | --- | --- |",
    ]
    for name, info in slices.items():
        lines.append(f"| {name} | {info['max']} | {info['current']} |")

    af = metrics.get("ai_fused", {})
    proc_rows = "".join(
        f"| {n} | {p['pid']} | {p['rss_mb']} | {p['pss_mb']} | {p.get('cgroup_mb', 0)} | {p['state']} |\n"
        for n, p in (metrics.get("process_memory") or {}).items()
    )
    total_pss = metrics.get("total_pss_mb")
    pss_ok = total_pss is not None and total_pss <= 280
    lines += [
        "",
        "## 进程级内存（RSS/PSS/cgroup，MB）",
        "",
        "| 服务 | PID | RSS | PSS | cgroup MemoryCurrent | 状态 |",
        "| --- | --- | --- | --- | --- | --- |",
        proc_rows.rstrip("\n") if proc_rows else "| （无） | | | | | |",
        f"| **总 PSS（全系统）** | | | **{total_pss if total_pss is not None else '?'}** | | "
        f"280MB 红线: {mark(pss_ok)} |",
        "",
        "> `dsh-daemon` 尚未落地（Linux 侧 dsh 构建待定），所以只有 ai-fused 有数；"
        "浏览器池与合成器在 Phase 2/3 才有进程。",
    ]
    lines += [
        "",
        "## /ai FUSE 层",
        "",
        f"- ai-fused 服务: **{af.get('service_active', '?')}**，挂载点 /ai: "
        f"{'存在' if af.get('mount_present') else '**缺失**'}",
        f"- /ai/system/info: {'解析成功' if af.get('info_ok') else '**失败**'}"
        f"（hostname={af.get('hostname')}, kernel={af.get('kernel')}, "
        f"mem={af.get('mem_total_mb')}MB）",
        f"- /ai/tasks/summary: {'解析成功' if af.get('summary_ok') else '**失败**'}",
        "- schema 校验：见 ci.sh 输出（`ai-system-info.json` / `ai-tasks-summary.json`）",
    ]

    lines += [
        "",
        "## KPI 对照（RFC §1.3，4GB 老机目标）",
        "",
        "| KPI | 目标 | 实测 | 结论 | 备注 |",
        "| --- | --- | --- | --- | --- |",
        f"| 冷启动到服务就绪 | {kpi['cold_boot_le_5s']['target']} | "
        f"{kpi['cold_boot_le_5s']['actual_s']} s | {mark(kpi['cold_boot_le_5s']['pass'])} | "
        f"{kpi['cold_boot_le_5s']['note']} |",
        f"| 无头空载内存 | {kpi['idle_ram_le_280mb']['target']} | "
        f"{kpi['idle_ram_le_280mb']['actual_mb']} MB | {mark(kpi['idle_ram_le_280mb']['pass'])} | "
        f"{kpi['idle_ram_le_280mb']['note']} |",
        "",
        "> 目标：**used ≤ 250MB**（红线 280MB 留 30MB 余量给 dsh 上线）。"
        "PSS 只作拆解，不进 KPI —— 口径以 RFC §1.3 的 `free -m` 为准。",
        "",
        "## dsh（DeepSeek Harness）",
        "",
        f"- 版本：`{metrics.get('dsh', {}).get('dsh_version', 'n/a')}`，"
        f"headless profile dump 行数：{metrics.get('dsh', {}).get('dsh_dump_config_lines', 'n/a')}",
        f"- dsh-daemon 服务：{metrics.get('dsh', {}).get('dsh_daemon_active', 'n/a')}"
        "（无凭证时按设计 SKIP，不空转）",
        f"- dsh 进程峰值 RSS：{metrics.get('dsh', {}).get('dsh_process_peak_rss_mb', 'n/a')} MB"
        "（无凭证，只量内存不跑任务）",
        f"- 缺凭证报错：`{metrics.get('dsh', {}).get('dsh_run_err_tail', '')}`",
        "",
        "## meminfo 拆解（MB）",
        "",
    ]
    for k, v in (metrics.get("meminfo") or {}).items():
        lines.append(f"- {k} = {v}")

    lines += [
        "",
        "## journald 错误样例",
        "",
        "```",
        *(metrics["journal_err_sample"] or ["(无)"]),
        "```",
        "",
    ]
    (run_dir / "summary.md").write_text("\n".join(lines), encoding="utf-8")
    print(json.dumps({"metrics": str(run_dir / "metrics.json"),
                      "summary": str(run_dir / "summary.md"),
                      "boot_total_s": boot.get("total_s"),
                      "used_mb": mem.get("used_mb"),
                      "kpi_pass": all(v["pass"] for v in kpi.values())}, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
