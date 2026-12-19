//! ai-fused — `/ai/*` FUSE 能力层（Phase 1 最小只读骨架）
//!
//! 只实现契约里的只读查询面，数据全部来自真实系统：
//!   /ai/system/info      CPU / 内存 / zram / 温度 / 电池 / 硬件型号
//!   /ai/system/power     当前电源态与合盖策略
//!   /ai/system/network   网卡 / IP / IM 网关 / Tailscale 状态
//!   /ai/tasks/summary    任务聚合摘要（供点阵看板直读）
//!   /ai/browser/pool     浏览器池容量（Phase 2 前恒为 0 配额）
//!
//! 契约见 `schemas/contracts.json`；本程序输出必须通过对应 JSON Schema。
//! 写入面（tasks/new、action、ctl、ui/*）在 Phase 1 一律返回 EROFS，不假装支持。

mod fsmeta;
mod workfs;
use std::ffi::OsStr;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use fuser::{
    FileAttr, FileType, Filesystem, MountOption, ReplyAttr, ReplyData, ReplyDirectory, ReplyEntry,
    ReplyOpen, ReplyWrite, Request,
};

const TTL: Duration = Duration::from_secs(1);
const BLOCK_SIZE: u32 = 512;

// inode 布局：目录用 2..29，静态文件用 10..21，动态空间从 1000 起（每个 10 个）
const ROOT: u64 = 1;
const DIR_SYSTEM: u64 = 2;
const DIR_TASKS: u64 = 3;
const DIR_BROWSER: u64 = 4;
const DIR_UI: u64 = 5;
const DIR_AUDIT: u64 = 6;
const DIR_SPACES: u64 = 20;
const DIR_FS: u64 = 30;
const FILE_FS_QUOTA: u64 = 31;

const FILE_INFO: u64 = 10;
const FILE_POWER: u64 = 11;
const FILE_NETWORK: u64 = 12;
const FILE_SUMMARY: u64 = 13;
const FILE_POOL: u64 = 14;
const FILE_NEW_SPACE: u64 = 21;
const FILE_LAST_REPLY: u64 = 22;

const SPACE_BASE: u64 = 1000;

// /ai/files/*（Phase 2 B2）：索引查询面
const DIR_FILES: u64 = 32;
const FILE_FILES_QUERY: u64 = 33;
const FILE_FILES_INDEX: u64 = 34;
const FILE_FILES_STATS: u64 = 35;

// C 阶段：快照 / 恢复 / 产物晋升（ext4 tar 兜底 + CAS）
const DIR_ARTIFACTS: u64 = 36;
const FILE_FS_SNAPSHOT: u64 = 37;
const FILE_FS_RESTORE: u64 = 38;
const FILE_FS_SNAPSHOTS: u64 = 39;
const FILE_PROMOTE: u64 = 40;

// 任务六态（DESKTOP-UI §3）：动态目录 /ai/tasks/<task_id>/{status,state,ctl,log}
const FILE_TASK_NEW: u64 = 41;
const TASK_BASE: u64 = 2000;

struct AiFs {
    /// 写 /ai/browser/new_space 之后，同一路径读回执（Phase 2 最小实现）
    last_reply: Mutex<Option<Vec<u8>>>,
    /// 写 /ai/files/query 之后，同一路径读回执（B2）
    files_reply: Mutex<Option<Vec<u8>>>,
    /// /work 闸门共享状态（配额/用量）
    work: workfs::Shared,
}

fn browser_state() -> PathBuf {
    PathBuf::from("/var/lib/ai-host/browser")
}

fn index_state() -> PathBuf {
    PathBuf::from("/var/lib/ai-host/index")
}

/// /ai/files/index：最近 200 条 JSONL（ai-workspaced 每 5s 落盘）
fn files_index_bytes() -> Vec<u8> {
    std::fs::read(index_state().join("recent.jsonl")).unwrap_or_default()
}

/// /ai/files/stats：索引守护没起来时也返回合法零值，不让 AI 拿到 ENOENT
fn files_stats_bytes() -> Vec<u8> {
    std::fs::read(index_state().join("stats.json")).unwrap_or_else(|_| {
        b"{\"files\":0,\"total_mb\":0.0,\"by_task\":[],\"dedupe_saved_mb\":0.0,\"index_lag_s\":0}\n"
            .to_vec()
    })
}

/// 写入口：写完读同一路径拿回执
fn is_write_entry(ino: u64) -> bool {
    ino == FILE_NEW_SPACE
        || ino == FILE_LAST_REPLY
        || ino == FILE_FILES_QUERY
        || ino == FILE_FS_SNAPSHOT
        || ino == FILE_FS_RESTORE
        || ino == FILE_PROMOTE
        || ino == FILE_TASK_NEW
        || is_task_ctl_ino(ino)
        || is_task_approve_ino(ino)
        || is_ctl_ino(ino)
}

/// /ai/tasks/<id>/ctl（六态控制写入口）
fn is_task_ctl_ino(ino: u64) -> bool {
    ino >= TASK_BASE && (ino - TASK_BASE) % 10 == 2
}

/// /ai/tasks/<id>/approve（L2 人工审批写入口；AI 不能自己批准）
fn is_task_approve_ino(ino: u64) -> bool {
    ino >= TASK_BASE && (ino - TASK_BASE) % 10 == 4
}

/// 转发给 ai-workspaced 的 fs 动作（写入口）
fn fs_op(ino: u64) -> Option<&'static str> {
    match ino {
        FILE_FS_SNAPSHOT => Some("snapshot"),
        FILE_FS_RESTORE => Some("restore"),
        FILE_PROMOTE => Some("promote"),
        _ => None,
    }
}

/// /ai/fs/snapshots：workspaced 维护的列表文件
fn snapshots_bytes() -> Vec<u8> {
    std::fs::read("/var/lib/ai-host/snapshots/index.json")
        .unwrap_or_else(|_| b"{\"total\":0,\"snapshots\":[]}\n".to_vec())
}

fn space_names() -> Vec<String> {
    let mut out = Vec::new();
    if let Ok(rd) = std::fs::read_dir(browser_state().join("spaces")) {
        for e in rd.flatten() {
            if e.path().is_dir() {
                out.push(e.file_name().to_string_lossy().to_string());
            }
        }
    }
    out.sort();
    out
}

fn space_inode(name: &str) -> Option<u64> {
    space_names()
        .iter()
        .position(|n| n == name)
        .map(|i| SPACE_BASE + (i as u64) * 10)
}

fn space_of_inode(ino: u64) -> Option<(String, u64)> {
    if ino < SPACE_BASE {
        return None;
    }
    let idx = (ino - SPACE_BASE) / 10;
    let kind = (ino - SPACE_BASE) % 10;
    space_names()
        .get(idx as usize)
        .map(|name| (name.clone(), kind))
}

fn now_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn read_str(path: &str) -> Option<String> {
    std::fs::read_to_string(path).ok()
}

fn read_trim(path: &str) -> Option<String> {
    read_str(path).map(|s| s.trim().to_string())
}

// ---------------------------------------------------------------- 采集实现

/// /proc/meminfo → (total_mb, available_mb)
fn meminfo_mb() -> (u64, u64) {
    let (mut total, mut avail) = (0u64, 0u64);
    if let Some(text) = read_str("/proc/meminfo") {
        for line in text.lines() {
            let mut it = line.split_whitespace();
            let key = it.next().unwrap_or("");
            let val: u64 = it.next().and_then(|v| v.parse().ok()).unwrap_or(0);
            match key {
                "MemTotal:" => total = val / 1024,
                "MemAvailable:" => avail = val / 1024,
                _ => {}
            }
        }
    }
    (total, avail)
}

/// zram 设备信息：(size_mb, used_mb, comp_ratio)
fn zram_info() -> Option<(u64, u64, f64)> {
    let disksize: u64 = read_trim("/sys/block/zram0/disksize")?.parse().ok()?;
    let mem_used: u64 = read_trim("/sys/block/zram0/mem_used_total")
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    let size_mb = disksize / 1024 / 1024;
    let used_mb = mem_used / 1024 / 1024;
    let ratio = if mem_used > 0 {
        disksize as f64 / mem_used as f64
    } else {
        0.0
    };
    Some((size_mb, used_mb, (ratio * 100.0).round() / 100.0))
}

fn cpu_model() -> String {
    if let Some(text) = read_str("/proc/cpuinfo") {
        for line in text.lines() {
            if let Some(rest) = line.strip_prefix("model name") {
                if let Some(v) = rest.split(':').nth(1) {
                    return v.trim().to_string();
                }
            }
        }
    }
    "unknown".to_string()
}

fn load_1m() -> f64 {
    read_trim("/proc/loadavg")
        .and_then(|s| s.split_whitespace().next().and_then(|v| v.parse().ok()))
        .unwrap_or(0.0)
}

fn temp_c() -> Option<f64> {
    let mut best: Option<f64> = None;
    if let Ok(entries) = std::fs::read_dir("/sys/class/thermal") {
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().to_string();
            if !name.starts_with("thermal_zone") {
                continue;
            }
            if let Some(t) = read_trim(&format!("/sys/class/thermal/{}/temp", name))
                .and_then(|v| v.parse::<f64>().ok())
            {
                let c = t / 1000.0;
                if c > 0.0 && c < 150.0 && best.map_or(true, |b| c > b) {
                    best = Some(c);
                }
            }
        }
    }
    best
}

fn battery() -> serde_json::Value {
    if let Ok(entries) = std::fs::read_dir("/sys/class/power_supply") {
        for e in entries.flatten() {
            let p = e.path();
            if let Some(t) = read_str(&format!("{}/type", p.display())) {
                if t.trim() == "Battery" {
                    let pct: f64 = read_trim(&format!("{}/capacity", p.display()))
                        .and_then(|v| v.parse().ok())
                        .unwrap_or(0.0);
                    let status = read_trim(&format!("{}/status", p.display())).unwrap_or_default();
                    return serde_json::json!({
                        "present": true,
                        "percent": pct,
                        "charging": status.starts_with("Charging"),
                    });
                }
            }
        }
    }
    serde_json::json!({ "present": false })
}

fn dmi(path: &str) -> String {
    read_trim(path).unwrap_or_default()
}

fn system_info() -> serde_json::Value {
    let (total, avail) = meminfo_mb();
    let cores = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(1);

    let mut doc = serde_json::json!({
        "ts": now_secs(),
        "kernel": read_trim("/proc/sys/kernel/osrelease").unwrap_or_default(),
        "host": {
            "hostname": read_trim("/proc/sys/kernel/hostname").unwrap_or_default(),
            "vendor": dmi("/sys/class/dmi/id/sys_vendor"),
            "model": dmi("/sys/class/dmi/id/product_name"),
            "arch": std::env::consts::ARCH,
        },
        "cpu": {
            "model": cpu_model(),
            "cores": cores,
            "load_1m": load_1m(),
        },
        "memory": {
            "total_mb": total,
            "available_mb": avail,
            "used_mb": total.saturating_sub(avail),
        },
        "battery": battery(),
    });

    if let Some((size, used, ratio)) = zram_info() {
        doc["memory"]["zram"] = serde_json::json!({
            "dev": "/dev/zram0",
            "size_mb": size,
            "used_mb": used,
            "comp_ratio": ratio,
        });
    }
    doc["disk"] = fsmeta::disk();
    doc["disk"] = fsmeta::disk();
    if let Some(t) = temp_c() {
        doc["thermal"] = serde_json::json!({ "temp_c": t.round() });
    }
    doc
}

fn power_mode() -> String {
    read_trim("/var/lib/ai-host/power-mode").unwrap_or_else(|| "active".to_string())
}

fn system_power() -> serde_json::Value {
    let mode = power_mode();
    let since = std::fs::metadata("/var/lib/ai-host/power-mode")
        .ok()
        .and_then(|m| m.modified().ok())
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_secs())
        .unwrap_or_else(|| now_secs() as u64);
    let source = if std::path::Path::new("/sys/class/power_supply/AC").exists() {
        "ac"
    } else if std::path::Path::new("/sys/class/power_supply/ACAD").exists() {
        "ac"
    } else {
        "unknown"
    };
    serde_json::json!({
        "mode": mode,
        "since": since,
        "lid_policy": "ignore",
        "dpms": if mode == "deep_idle" { "off" } else { "on" },
        "power_source": source,
    })
}

fn interface_ip(name: &str, v6: bool) -> Vec<String> {
    let mut out = Vec::new();
    if let Ok(entries) = std::fs::read_dir("/sys/class/net") {
        for e in entries.flatten() {
            if e.file_name() != name {
                continue;
            }
            let base = if v6 { "ipv6" } else { "ipv4" };
            // 优先用 /proc/net/fib_trie 太重；这里读 if_inet6 与 route 简化处理
            if v6 {
                if let Some(t) = read_str("/proc/net/if_inet6") {
                    for line in t.lines() {
                        let mut it = line.split_whitespace();
                        let hex = it.next().unwrap_or("");
                        let ifname = it.nth(4).unwrap_or("");
                        if ifname == name && !hex.is_empty() {
                            let mut parts = Vec::new();
                            for i in (0..32).step_by(4) {
                                parts.push(u16::from_str_radix(&hex[i..i + 4], 16).unwrap_or(0));
                            }
                            let addr = std::net::Ipv6Addr::new(
                                parts[0], parts[1], parts[2], parts[3], parts[4], parts[5],
                                parts[6], parts[7],
                            );
                            out.push(addr.to_string());
                        }
                    }
                }
            } else {
                let _ = base;
            }
        }
    }
    out
}

fn link_up(name: &str) -> bool {
    read_trim(&format!("/sys/class/net/{}/operstate", name))
        .map(|s| s == "up")
        .unwrap_or(false)
}

fn system_network() -> serde_json::Value {
    let mut links = Vec::new();
    if let Ok(entries) = std::fs::read_dir("/sys/class/net") {
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().to_string();
            if name == "lo" {
                continue;
            }
            let kind = if name.starts_with("wl") {
                "wifi"
            } else if name.starts_with("en") || name.starts_with("eth") {
                "ethernet"
            } else {
                "other"
            };
            let mut link = serde_json::json!({
                "name": name,
                "kind": kind,
                "up": link_up(&name),
            });
            let v6 = interface_ip(&name, true);
            if !v6.is_empty() {
                link["ipv6"] = serde_json::json!(v6);
            }
            links.push(link);
        }
    }
    serde_json::json!({
        "ts": now_secs(),
        "hostname": read_trim("/proc/sys/kernel/hostname").unwrap_or_default(),
        "links": links,
        "im_gateway": { "provider": "none", "online": false, "reconnect_backoff_s": 0 },
        "tailscale": { "enabled": false, "online": false },
    })
}

fn tasks_root() -> PathBuf {
    PathBuf::from("/var/lib/ai-host/tasks")
}

/// /ai/tasks 下的任务目录（有 state.json 才算）
fn task_names() -> Vec<String> {
    let mut out = Vec::new();
    if let Ok(rd) = std::fs::read_dir(tasks_root()) {
        for e in rd.flatten() {
            if e.path().join("state.json").is_file() {
                out.push(e.file_name().to_string_lossy().to_string());
            }
        }
    }
    out.sort();
    out
}

fn task_inode(name: &str) -> Option<u64> {
    task_names()
        .iter()
        .position(|n| n == name)
        .map(|i| TASK_BASE + (i as u64) * 10)
}

fn task_of_inode(ino: u64) -> Option<(String, u64)> {
    if ino < TASK_BASE {
        return None;
    }
    let idx = (ino - TASK_BASE) / 10;
    let kind = (ino - TASK_BASE) % 10;
    task_names().get(idx as usize).map(|n| (n.clone(), kind))
}

fn task_state_raw(name: &str) -> Option<serde_json::Value> {
    let p = tasks_root().join(name).join("state.json");
    std::fs::read_to_string(p)
        .ok()
        .and_then(|t| serde_json::from_str(&t).ok())
}

/// /ai/tasks/<id>/status（或 /state 别名）：只投影契约字段，不泄露 goal/scopes/history
fn task_status_bytes(name: &str) -> Option<Vec<u8>> {
    let st = task_state_raw(name)?;
    let mut doc = serde_json::json!({
        "task_id": st.get("task_id").cloned().unwrap_or(serde_json::Value::String(name.to_string())),
        "state": st.get("state").cloned().unwrap_or(serde_json::Value::String("running".into())),
        "step": st.get("step").cloned().unwrap_or(serde_json::Value::String("0/0".into())),
        "elapsed_sec": st.get("elapsed_sec").cloned().unwrap_or(serde_json::json!(0)),
    });
    for k in ["label", "space_id", "error", "updated_at"] {
        if let Some(v) = st.get(k) {
            doc[k] = v.clone();
        }
    }
    let mut b = serde_json::to_vec_pretty(&doc).ok()?;
    b.push(b'\n');
    Some(b)
}

fn task_log_bytes(name: &str) -> Option<Vec<u8>> {
    std::fs::read(tasks_root().join(name).join("log.txt")).ok()
}

/// /ai/tasks/<id>/approval：待审批单（人读 token 后再 echo 进 approve）
fn task_approval_bytes(name: &str) -> Option<Vec<u8>> {
    let st = task_state_raw(name)?;
    let mut doc = serde_json::json!({
        "task_id": name,
        "state": st.get("state").cloned().unwrap_or(serde_json::json!("running")),
        "level": st.get("level").cloned().unwrap_or(serde_json::json!("L1")),
        "approval": st.get("approval").cloned().unwrap_or(serde_json::Value::Null),
    });
    let mut b = serde_json::to_vec_pretty(&doc).ok()?;
    b.push(b'\n');
    Some(b)
}

/// 任务摘要：读 `/var/lib/ai-host/tasks/summary.json`（Phase 4 起由任务管理器写入），
/// 没有就输出"零任务"的合法文档，保证看板永远有东西可画。
fn tasks_summary() -> serde_json::Value {
    if let Some(text) = read_str("/var/lib/ai-host/tasks/summary.json") {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(&text) {
            return v;
        }
    }
    let mode = power_mode();
    // 六态计数：扫 /var/lib/ai-host/tasks/*/state.json（数量级是几十，不是热路径）
    let mut counts: std::collections::BTreeMap<String, u64> = std::collections::BTreeMap::new();
    for st in ["waiting", "running", "paused", "manual", "done", "cancelled"] {
        counts.insert(st.to_string(), 0u64);
    }
    let mut headline = Vec::new();
    for name in task_names() {
        if let Some(st) = task_state_raw(&name) {
            let state = st.get("state").and_then(|v| v.as_str()).unwrap_or("running").to_string();
            *counts.entry(state.clone()).or_insert(0) += 1;
            if matches!(state.as_str(), "waiting" | "running" | "paused" | "manual") && headline.len() < 8 {
                let created = st.get("created_at").and_then(|v| v.as_i64()).unwrap_or(0);
                let label = st
                    .get("label")
                    .and_then(|v| v.as_str())
                    .unwrap_or("TASK")
                    .chars()
                    .map(|c| if c.is_ascii_alphanumeric() || c == '_' { c.to_ascii_uppercase() } else { '_' })
                    .take(32)
                    .collect::<String>();
                headline.push(serde_json::json!({
                    "id": name,
                    "label": label,
                    "step": st.get("step").cloned().unwrap_or(serde_json::Value::String("0/0".into())),
                    "elapsed_s": (now_secs() - created).max(0),
                    "state": state,
                }));
            }
        }
    }
    let states: serde_json::Value = serde_json::json!({
        "waiting": counts.get("waiting").unwrap_or(&0),
        "running": counts.get("running").unwrap_or(&0),
        "paused": counts.get("paused").unwrap_or(&0),
        "manual": counts.get("manual").unwrap_or(&0),
        "done": counts.get("done").unwrap_or(&0),
        "cancelled": counts.get("cancelled").unwrap_or(&0),
    });
    let active = counts.get("running").unwrap_or(&0) + counts.get("paused").unwrap_or(&0) + counts.get("manual").unwrap_or(&0);
    let pool = browser_pool();
    serde_json::json!({
        "power_mode": mode,
        "active_tasks": active,
        "waiting_approval": counts.get("waiting").unwrap_or(&0),
        "browser_spaces": {
            "active": pool.get("active_spaces").cloned().unwrap_or(serde_json::json!(0)),
            "frozen": pool.get("evictable_spaces").cloned().unwrap_or(serde_json::json!(0)),
            "ram_mb": pool.get("ram_mb").cloned().unwrap_or(serde_json::json!(0)),
        },
        "headline": headline,
        "states": states,
        "updated_at": now_secs(),
    })
}

fn browser_pool() -> serde_json::Value {
    if let Some(text) = read_str("/var/lib/ai-host/browser/pool.json") {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(&text) {
            return v;
        }
    }
    serde_json::json!({
        "ts": now_secs(),
        "active_spaces": 0,
        "evictable_spaces": 0,
        "ram_mb": 0,
        "quota": { "active_max": 4, "evictable_max": 15 },
    })
}

fn content_for(ino: u64) -> Option<Vec<u8>> {
    let doc = match ino {
        FILE_INFO => system_info(),
        FILE_POWER => system_power(),
        FILE_NETWORK => system_network(),
        FILE_SUMMARY => tasks_summary(),
        FILE_POOL => browser_pool(),
        FILE_FS_QUOTA => fsmeta::quota(),
        FILE_FILES_INDEX => return Some(files_index_bytes()),
        _ if ino >= TASK_BASE => {
            let (name, kind) = match task_of_inode(ino) {
                Some(v) => v,
                None => return None,
            };
            return match kind {
                1 => task_status_bytes(&name),
                3 => task_log_bytes(&name).or_else(|| Some(Vec::new())),
                5 => task_approval_bytes(&name),
                _ => None,
            };
        }
        FILE_FILES_STATS => return Some(files_stats_bytes()),
        FILE_FS_SNAPSHOTS => return Some(snapshots_bytes()),
        _ => return None,
    };
    let mut bytes = serde_json::to_vec_pretty(&doc).ok()?;
    bytes.push(b'\n');
    Some(bytes)
}

/// 写入口的回执内容（new_space/ctl 共用 last_reply；/ai/files/query 单独一份）
fn reply_bytes(fs: &AiFs, ino: u64) -> Option<Vec<u8>> {
    if ino == FILE_FILES_QUERY {
        fs.files_reply.lock().ok().and_then(|g| g.clone())
    } else if ino == FILE_NEW_SPACE
        || ino == FILE_LAST_REPLY
        || ino == FILE_TASK_NEW
        || is_task_ctl_ino(ino)
        || is_task_approve_ino(ino)
        || is_ctl_ino(ino)
        || fs_op(ino).is_some()
    {
        fs.last_reply.lock().ok().and_then(|g| g.clone())
    } else {
        None
    }
}

// ---------------------------------------------------------------- FUSE 接口

fn dir_attr(ino: u64) -> FileAttr {
    FileAttr {
        ino,
        size: 0,
        blocks: 0,
        atime: SystemTime::now(),
        mtime: SystemTime::now(),
        ctime: SystemTime::now(),
        crtime: SystemTime::now(),
        kind: FileType::Directory,
        perm: 0o555,
        nlink: 2,
        uid: 0,
        gid: 0,
        rdev: 0,
        blksize: BLOCK_SIZE,
        flags: 0,
    }
}

fn file_attr(ino: u64, size: u64) -> FileAttr {
    // 写入口（new_space / <space>/ctl）必须是可写权限，否则内核在 VFS 层就拒绝，
    // 到不了我们的 write 回调（实测会报 ENOSYS/EPERM）。
    let perm = if ino == FILE_NEW_SPACE || ino == FILE_LAST_REPLY || is_ctl_ino(ino) { 0o200 } else { 0o444 };
    FileAttr {
        ino,
        size,
        blocks: size.div_ceil(BLOCK_SIZE as u64),
        atime: SystemTime::now(),
        mtime: SystemTime::now(),
        ctime: SystemTime::now(),
        crtime: SystemTime::now(),
        kind: FileType::RegularFile,
        perm,
        nlink: 1,
        uid: 0,
        gid: 0,
        rdev: 0,
        blksize: BLOCK_SIZE,
        flags: 0,
    }
}

const DIRS: [(u64, &str); 6] = [
    (ROOT, ""),
    (DIR_SYSTEM, "system"),
    (DIR_TASKS, "tasks"),
    (DIR_BROWSER, "browser"),
    (DIR_UI, "ui"),
    (DIR_AUDIT, "audit"),
];

fn parent_of(ino: u64) -> Option<u64> {
    if ino >= SPACE_BASE {
        let kind = (ino - SPACE_BASE) % 10;
        return Some(if kind == 0 { DIR_SPACES } else { ino - kind });
    }
    if ino >= TASK_BASE {
        let kind = (ino - TASK_BASE) % 10;
        return Some(if kind == 0 { DIR_TASKS } else { ino - kind });
    }
    Some(match ino {
        DIR_SYSTEM | DIR_TASKS | DIR_BROWSER | DIR_UI | DIR_AUDIT | DIR_SPACES | DIR_FS | DIR_FILES | DIR_ARTIFACTS => ROOT,
        FILE_INFO | FILE_POWER | FILE_NETWORK => DIR_SYSTEM,
        FILE_SUMMARY | FILE_TASK_NEW => DIR_TASKS,
        FILE_POOL | FILE_NEW_SPACE | FILE_LAST_REPLY => DIR_BROWSER,
        FILE_FS_QUOTA | FILE_FS_SNAPSHOT | FILE_FS_RESTORE | FILE_FS_SNAPSHOTS => DIR_FS,
        FILE_PROMOTE => DIR_ARTIFACTS,
        FILE_FILES_QUERY | FILE_FILES_INDEX | FILE_FILES_STATS => DIR_FILES,
        _ => return None,
    })
}

fn child_ino(parent: u64, name: &OsStr) -> Option<u64> {
    let n = name.to_str()?;
    if parent == DIR_SPACES {
        return space_inode(n);
    }
    if parent >= TASK_BASE && (parent - TASK_BASE) % 10 == 0 {
        return match n {
            "status" | "state" => Some(parent + 1),
            "ctl" => Some(parent + 2),
            "log" => Some(parent + 3),
            "approve" => Some(parent + 4),
            "approval" => Some(parent + 5),
            _ => None,
        };
    }
    if parent >= SPACE_BASE && (parent - SPACE_BASE) % 10 == 0 {
        return match n {
            "meta" => Some(parent + 1),
            "ctl" => Some(parent + 2),
            "snapshot" => Some(parent + 3),
            _ => None,
        };
    }
    let hit = match parent {
        ROOT => match n {
            "fs" => DIR_FS,
            "files" => DIR_FILES,
            "artifacts" => DIR_ARTIFACTS,
            "system" => DIR_SYSTEM,
            "tasks" => DIR_TASKS,
            "browser" => DIR_BROWSER,
            "ui" => DIR_UI,
            "audit" => DIR_AUDIT,
            _ => 0,
        },
        DIR_SYSTEM => match n {
            "info" => FILE_INFO,
            "power" => FILE_POWER,
            "network" => FILE_NETWORK,
            _ => 0,
        },
        DIR_TASKS => match n {
            "summary" => FILE_SUMMARY,
            "new" => FILE_TASK_NEW,
            _ => task_inode(n).unwrap_or(0),
        },
        DIR_FS => match n {
            "quota" => FILE_FS_QUOTA,
            "snapshot" => FILE_FS_SNAPSHOT,
            "restore" => FILE_FS_RESTORE,
            "snapshots" => FILE_FS_SNAPSHOTS,
            _ => 0,
        },
        DIR_ARTIFACTS => match n {
            "promote" => FILE_PROMOTE,
            _ => 0,
        },
        DIR_FILES => match n {
            "query" => FILE_FILES_QUERY,
            "index" => FILE_FILES_INDEX,
            "stats" => FILE_FILES_STATS,
            _ => 0,
        },
        DIR_BROWSER => match n {
            "pool" => FILE_POOL,
            "new_space" => FILE_NEW_SPACE,
            "last_reply" => FILE_LAST_REPLY,
            "spaces" => DIR_SPACES,
            _ => 0,
        },
        _ => 0,
    };
    if hit == 0 { None } else { Some(hit) }
}

fn is_dir(ino: u64) -> bool {
    DIRS.iter().any(|(i, _)| *i == ino)
        || ino == ROOT
        || ino == DIR_SPACES
    || ino == DIR_FS
        || ino == DIR_FILES
        || ino == DIR_ARTIFACTS
        || (ino >= TASK_BASE && (ino - TASK_BASE) % 10 == 0)
        || (ino >= SPACE_BASE && (ino - SPACE_BASE) % 10 == 0)
}

fn space_meta_bytes(ino: u64) -> Option<Vec<u8>> {
    let (name, kind) = space_of_inode(ino)?;
    if kind != 1 {
        return None;
    }
    let p = browser_state().join("spaces").join(&name).join("meta.json");
    std::fs::read(p).ok()
}

fn is_ctl_ino(ino: u64) -> bool {
    ino >= SPACE_BASE && (ino - SPACE_BASE) % 10 == 2
}

fn is_snapshot_ino(ino: u64) -> bool {
    ino >= SPACE_BASE && (ino - SPACE_BASE) % 10 == 3
}

fn space_snapshot_bytes(ino: u64) -> Option<Vec<u8>> {
    let (name, _kind) = space_of_inode(ino)?;
    std::fs::read(browser_state().join("spaces").join(&name).join("snapshot")).ok()
}

fn enqueue_request(doc: serde_json::Value) -> String {
    let rid = format!("req_{}", now_secs());
    let mut doc = doc;
    // 调用方可用 request_id 表达幂等意图；内部 rid 用于回执关联，两者不能混用，
    // 所以把用户的 key 复制到 idempotency_key，再覆盖 request_id。
    if let Some(user_key) = doc.get("request_id").and_then(|v| v.as_str()).map(|s| s.to_string()) {
        if !user_key.is_empty() {
            doc["idempotency_key"] = serde_json::Value::String(user_key);
        }
    }
    doc["request_id"] = serde_json::Value::String(rid.clone());
    let dir = browser_state().join("queue");
    let _ = std::fs::create_dir_all(&dir);
    let _ = std::fs::write(dir.join(format!("{rid}.json")), doc.to_string());
    rid
}

fn wait_reply(rid: &str, timeout: Duration) -> Option<Vec<u8>> {
    let p = browser_state()
        .join("queue")
        .join("replies")
        .join(format!("{rid}.json"));
    let start = std::time::Instant::now();
    while start.elapsed() < timeout {
        if let Ok(v) = std::fs::read(&p) {
            let _ = std::fs::remove_file(&p);
            return Some(v);
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    None
}

// ---------------------------------------------------------------- 索引查询 IPC
//
// /ai/files/query 是 WO 伪文件：写入 JSON 查询 → 通过 unix socket 发给
// ai-workspaced（systemd socket activation：没人连就 0 内存），答案在同一连接上回传。
// /work 的写事件也会往同一个 socket 发一个字节，唤醒索引器增量导入 spool。

const INDEX_SOCK: &str = "/run/ai-host/workspaced.sock";

/// 一次性请求：connect → 写一行 JSON → 关闭写端 → 读到 EOF。
/// 返回 None 表示索引器没起来/超时（调用方决定降级）。
fn ws_call(payload: &str, timeout: Duration) -> Option<String> {
    use std::io::{Read, Write};
    let mut s = std::os::unix::net::UnixStream::connect(INDEX_SOCK).ok()?;
    s.set_write_timeout(Some(timeout)).ok()?;
    s.set_read_timeout(Some(timeout)).ok()?;
    s.write_all(payload.as_bytes()).ok()?;
    s.write_all(b"\n").ok()?;
    s.shutdown(std::net::Shutdown::Write).ok()?;
    let mut out = String::new();
    s.read_to_string(&mut out).ok()?;
    if out.trim().is_empty() {
        None
    } else {
        Some(out)
    }
}

/// 写事件唤醒：节流到 150ms 一次，避免 10 万次创建就打 10 万次 connect。
static LAST_WAKE_MS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

pub(crate) fn wake_workspaced() {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    let last = LAST_WAKE_MS.load(std::sync::atomic::Ordering::Relaxed);
    if now.saturating_sub(last) < 150 {
        return;
    }
    LAST_WAKE_MS.store(now, std::sync::atomic::Ordering::Relaxed);
    let _ = ws_call("{\"op\":\"wake\"}", Duration::from_secs(2));
}

fn query_files(doc: serde_json::Value) -> Option<Vec<u8>> {
    let mut doc = doc;
    doc["op"] = serde_json::Value::String("query".into());
    match ws_call(&doc.to_string(), Duration::from_secs(5)) {
        Some(s) => Some(s.into_bytes()),
        None => None,
    }
}

impl Filesystem for AiFs {
    fn lookup(&mut self, _req: &Request<'_>, parent: u64, name: &OsStr, reply: ReplyEntry) {
        bump_traversal();
        match child_ino(parent, name) {
            Some(ino) => {
                if is_dir(ino) {
                    reply.entry(&TTL, &dir_attr(ino), 0);
                } else {
                    // 写入口的回执长度必须来自回执本身，否则 lookup 缓存 size=0，
                    // 紧接着的 `cat` 会在 VFS 层拿 0 字节（实测踩过）。
                    let size = if is_write_entry(ino) {
                        reply_bytes(self, ino).map(|b| b.len() as u64).unwrap_or(0)
                    } else {
                        content_for(ino)
                            .or_else(|| space_meta_bytes(ino))
                            .or_else(|| space_snapshot_bytes(ino))
                            .map(|c| c.len() as u64)
                            .unwrap_or(0)
                    };
                    reply.entry(&TTL, &file_attr(ino, size), 0);
                }
            }
            None => reply.error(libc::ENOENT),
        }
    }

    fn getattr(&mut self, _req: &Request<'_>, ino: u64, _fh: Option<u64>, reply: ReplyAttr) {
        bump_traversal();
        if is_dir(ino) {
            reply.attr(&TTL, &dir_attr(ino));
        } else if is_write_entry(ino) {
            // 回执的长度必须如实上报，否则内核按 size=0 直接 EOF，cat 读不到内容
            let size = reply_bytes(self, ino).map(|b| b.len() as u64).unwrap_or(0);
            reply.attr(&TTL, &file_attr(ino, size));
        } else if let Some(bytes) = content_for(ino).or_else(|| space_meta_bytes(ino)).or_else(|| space_snapshot_bytes(ino)) {
            reply.attr(&TTL, &file_attr(ino, bytes.len() as u64));
        } else if is_ctl_ino(ino) {
            reply.attr(&TTL, &file_attr(ino, 0));
        } else {
            reply.error(libc::ENOENT);
        }
    }

    fn open(&mut self, _req: &Request<'_>, ino: u64, flags: i32, reply: ReplyOpen) {
        let writable = flags & libc::O_ACCMODE != libc::O_RDONLY;
        let write_target = is_write_entry(ino);
        if writable {
            if write_target {
                reply.opened(0, 0);
            } else {
                reply.error(libc::EROFS);
            }
            return;
        }
        if content_for(ino).is_none() && space_meta_bytes(ino).is_none() && space_snapshot_bytes(ino).is_none() && !write_target {
            reply.error(libc::ENOENT);
            return;
        }
        reply.opened(0, 0);
    }

    fn setattr(
        &mut self,
        _req: &Request<'_>,
        ino: u64,
        _mode: Option<u32>,
        _uid: Option<u32>,
        _gid: Option<u32>,
        size: Option<u64>,
        _atime: Option<fuser::TimeOrNow>,
        _mtime: Option<fuser::TimeOrNow>,
        _ctime: Option<SystemTime>,
        _fh: Option<u64>,
        _crtime: Option<SystemTime>,
        _chgtime: Option<SystemTime>,
        _bkuptime: Option<SystemTime>,
        _flags: Option<u32>,
        reply: ReplyAttr,
    ) {
        // `echo > /ai/browser/new_space` 会带 O_TRUNC，内核先发 setattr(size=0)。
        // 写入口是伪文件，接受截断（内容本来就由 write 决定），否则整次写入 ENOSYS。
        let write_target = is_write_entry(ino);
        if !write_target && size.unwrap_or(0) != 0 {
            reply.error(libc::EROFS);
            return;
        }
        let current = if write_target {
            0
        } else {
            content_for(ino)
                .or_else(|| space_meta_bytes(ino))
                .map(|b| b.len() as u64)
                .unwrap_or(0)
        };
        reply.attr(&TTL, &file_attr(ino, current));
    }

    fn write(
        &mut self,
        _req: &Request<'_>,
        ino: u64,
        _fh: u64,
        offset: i64,
        data: &[u8],
        _write_flags: u32,
        _flags: i32,
        _lock: Option<u64>,
        reply: ReplyWrite,
    ) {
        bump_io();
        if offset != 0 {
            reply.error(libc::EINVAL);
            return;
        }
        let text = String::from_utf8_lossy(data).to_string();
        let Ok(parsed) = serde_json::from_str::<serde_json::Value>(&text) else {
            reply.error(libc::EINVAL);
            return;
        };

        if ino == FILE_TASK_NEW {
            let mut doc = parsed;
            doc["op"] = serde_json::Value::String("task_new".into());
            match ws_call(&doc.to_string(), Duration::from_secs(20)) {
                Some(resp) => {
                    *self.last_reply.lock().unwrap() = Some(resp.into_bytes());
                    reply.written(data.len() as u32);
                }
                None => reply.error(libc::ETIMEDOUT),
            }
            return;
        }

        if is_task_approve_ino(ino) {
            let Some((task_id, _)) = task_of_inode(ino - 4) else {
                reply.error(libc::ENOENT);
                return;
            };
            let mut doc = parsed;
            doc["op"] = serde_json::Value::String("task_approve".into());
            doc["task_id"] = serde_json::Value::String(task_id);
            if doc.get("actor").is_none() {
                doc["actor"] = serde_json::Value::String("human".into());
            }
            match ws_call(&doc.to_string(), Duration::from_secs(20)) {
                Some(resp) => {
                    *self.last_reply.lock().unwrap() = Some(resp.into_bytes());
                    reply.written(data.len() as u32);
                }
                None => reply.error(libc::ETIMEDOUT),
            }
            return;
        }

        if is_task_ctl_ino(ino) {
            let Some((task_id, _)) = task_of_inode(ino - 2) else {
                reply.error(libc::ENOENT);
                return;
            };
            let mut doc = parsed;
            // 用户写的 op（pause/resume/...）要保留成 action，不能被内部协议字段覆盖
            if let Some(v) = doc.get("op").cloned() {
                doc["action"] = v;
            }
            doc["op"] = serde_json::Value::String("task_ctl".into());
            doc["task_id"] = serde_json::Value::String(task_id);
            match ws_call(&doc.to_string(), Duration::from_secs(20)) {
                Some(resp) => {
                    *self.last_reply.lock().unwrap() = Some(resp.into_bytes());
                    reply.written(data.len() as u32);
                }
                None => reply.error(libc::ETIMEDOUT),
            }
            return;
        }

        if let Some(op) = fs_op(ino) {
            // 快照/恢复可能跑几十秒：超时给足，失败必须明确报错
            let mut doc = parsed;
            doc["op"] = serde_json::Value::String(op.into());
            match ws_call(&doc.to_string(), Duration::from_secs(120)) {
                Some(resp) => {
                    *self.last_reply.lock().unwrap() = Some(resp.into_bytes());
                    reply.written(data.len() as u32);
                }
                None => reply.error(libc::ETIMEDOUT),
            }
            return;
        }

        if ino == FILE_FILES_QUERY {
            // 查询 DSL 在 FUSE 层先做硬校验（path_prefix 必填、limit ≤200），
            // 不让空前缀/超限请求进到索引守护，杜绝全库扫。
            let prefix = parsed.get("path_prefix").and_then(|v| v.as_str()).unwrap_or("");
            if prefix.len() < 2 || prefix.len() > 512 {
                reply.error(libc::EINVAL);
                return;
            }
            if let Some(limit) = parsed.get("limit").and_then(|v| v.as_u64()) {
                if limit == 0 || limit > 200 {
                    reply.error(libc::EINVAL);
                    return;
                }
            }
            match query_files(parsed) {
                Some(bytes) => {
                    *self.files_reply.lock().unwrap() = Some(bytes);
                    reply.written(data.len() as u32);
                }
                None => reply.error(libc::ETIMEDOUT),
            }
            return;
        }

        if ino == FILE_NEW_SPACE || ino == FILE_LAST_REPLY {
            let mut doc = parsed;
            doc["kind"] = serde_json::Value::String("new_space".into());
            let rid = enqueue_request(doc);
            match wait_reply(&rid, Duration::from_secs(20)) {
                Some(bytes) => {
                    *self.last_reply.lock().unwrap() = Some(bytes);
                    reply.written(data.len() as u32);
                }
                None => reply.error(libc::ETIMEDOUT),
            }
            return;
        }

        if is_ctl_ino(ino) {
            let Some((space_id, _)) = space_of_inode(ino - 2) else {
                reply.error(libc::ENOENT);
                return;
            };
            let mut doc = parsed;
            doc["kind"] = serde_json::Value::String("ctl".into());
            doc["space_id"] = serde_json::Value::String(space_id);
            let rid = enqueue_request(doc);
            match wait_reply(&rid, Duration::from_secs(20)) {
                Some(bytes) => { *self.last_reply.lock().unwrap() = Some(bytes); reply.written(data.len() as u32); }
                None => reply.error(libc::ETIMEDOUT),
            }
            return;
        }

        reply.error(libc::EROFS);
    }

    fn read(
        &mut self,
        _req: &Request<'_>,
        ino: u64,
        _fh: u64,
        offset: i64,
        size: u32,
        _flags: i32,
        _lock: Option<u64>,
        reply: ReplyData,
    ) {
        bump_io();
        let bytes = if is_write_entry(ino) {
            reply_bytes(self, ino).unwrap_or_else(|| b"{}".to_vec())
        } else if let Some(b) = space_meta_bytes(ino).or_else(|| space_snapshot_bytes(ino)) {
            b
        } else if let Some(b) = content_for(ino) {
            b
        } else if is_ctl_ino(ino) {
            Vec::new()
        } else {
            reply.error(libc::ENOENT);
            return;
        };
        let start = offset.max(0) as usize;
        if start >= bytes.len() {
            reply.data(&[]);
            return;
        }
        let end = (start + size as usize).min(bytes.len());
        reply.data(&bytes[start..end]);
    }

    fn readdir(
        &mut self,
        _req: &Request<'_>,
        ino: u64,
        _fh: u64,
        offset: i64,
        mut reply: ReplyDirectory,
    ) {
        bump_traversal();
        let mut entries: Vec<(u64, FileType, String)> = vec![
            (ino, FileType::Directory, ".".to_string()),
            (parent_of(ino).unwrap_or(ino), FileType::Directory, "..".to_string()),
        ];
        match ino {
            ROOT => {
                for (i, n) in [
                    (DIR_FS, "fs"),
                    (DIR_FILES, "files"),
                    (DIR_ARTIFACTS, "artifacts"),
                    (DIR_SYSTEM, "system"),
                    (DIR_TASKS, "tasks"),
                    (DIR_BROWSER, "browser"),
                    (DIR_UI, "ui"),
                    (DIR_AUDIT, "audit"),
                ] {
                    entries.push((i, FileType::Directory, n.to_string()));
                }
            }
            DIR_SYSTEM => {
                for (i, n) in [
                    (FILE_INFO, "info"),
                    (FILE_POWER, "power"),
                    (FILE_NETWORK, "network"),
                ] {
                    entries.push((i, FileType::RegularFile, n.to_string()));
                }
            }
            DIR_TASKS => {
                entries.push((FILE_SUMMARY, FileType::RegularFile, "summary".to_string()));
                entries.push((FILE_TASK_NEW, FileType::RegularFile, "new".to_string()));
                for name in task_names() {
                    if let Some(i) = task_inode(&name) {
                        entries.push((i, FileType::Directory, name));
                    }
                }
            }
            DIR_FS => {
                entries.push((FILE_FS_QUOTA, FileType::RegularFile, "quota".to_string()));
                entries.push((FILE_FS_SNAPSHOT, FileType::RegularFile, "snapshot".to_string()));
                entries.push((FILE_FS_RESTORE, FileType::RegularFile, "restore".to_string()));
                entries.push((FILE_FS_SNAPSHOTS, FileType::RegularFile, "snapshots".to_string()));
            }
            DIR_ARTIFACTS => entries.push((FILE_PROMOTE, FileType::RegularFile, "promote".to_string())),
            DIR_FILES => {
                entries.push((FILE_FILES_QUERY, FileType::RegularFile, "query".to_string()));
                entries.push((FILE_FILES_INDEX, FileType::RegularFile, "index".to_string()));
                entries.push((FILE_FILES_STATS, FileType::RegularFile, "stats".to_string()));
            }
            DIR_BROWSER => {
                entries.push((FILE_POOL, FileType::RegularFile, "pool".to_string()));
                entries.push((FILE_NEW_SPACE, FileType::RegularFile, "new_space".to_string()));
                entries.push((DIR_SPACES, FileType::Directory, "spaces".to_string()));
            }
            DIR_SPACES => {
                for name in space_names() {
                    if let Some(i) = space_inode(&name) {
                        entries.push((i, FileType::Directory, name));
                    }
                }
            }
            _ => {
                if ino >= TASK_BASE && (ino - TASK_BASE) % 10 == 0 {
                    entries.push((ino + 1, FileType::RegularFile, "status".to_string()));
                    entries.push((ino + 2, FileType::RegularFile, "ctl".to_string()));
                    entries.push((ino + 3, FileType::RegularFile, "log".to_string()));
                    entries.push((ino + 4, FileType::RegularFile, "approve".to_string()));
                    entries.push((ino + 5, FileType::RegularFile, "approval".to_string()));
                } else if ino >= SPACE_BASE && (ino - SPACE_BASE) % 10 == 0 {
                    entries.push((ino + 1, FileType::RegularFile, "meta".to_string()));
                    entries.push((ino + 2, FileType::RegularFile, "ctl".to_string()));
                    entries.push((ino + 3, FileType::RegularFile, "snapshot".to_string()));
                }
            }
        }
        for (i, (ino, kind, name)) in entries.into_iter().enumerate().skip(offset as usize) {
            if reply.add(ino, (i + 1) as i64, kind, name) {
                break;
            }
        }
        reply.ok();
    }
}

// ---- 反扫盘：FUSE 侧 inode 遍历计数 ----
//
// "inode 遍历 >5 万次/10s" 这个信号 io.stat 里没有（它只有块层字节/IOPS），
// 所以由 FUSE 层自己数：lookup/getattr/readdir 每次 +1，每 5s 落盘给
// ai-workspaced 的检测器读。计数器只增不减，检测器算差分。
static OP_TRAVERSAL: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
static OP_IO: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

pub(crate) fn bump_traversal() {
    OP_TRAVERSAL.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
}

pub(crate) fn bump_io() {
    OP_IO.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
}

/// 每 5s 把 FUSE 计数写进 index/fuse-ops.json（workspaced 读它算 10s 差分）
fn fuse_ops_writer() {
    std::thread::spawn(|| loop {
        std::thread::sleep(Duration::from_secs(5));
        let doc = serde_json::json!({
            "traversal": OP_TRAVERSAL.load(std::sync::atomic::Ordering::Relaxed),
            "io_ops": OP_IO.load(std::sync::atomic::Ordering::Relaxed),
            "pid": std::process::id(),
            "ts": now_secs(),
        });
        let dir = index_state();
        let _ = std::fs::create_dir_all(&dir);
        let tmp = dir.join("fuse-ops.json.tmp");
        if std::fs::write(&tmp, doc.to_string()).is_ok() {
            let _ = std::fs::rename(&tmp, dir.join("fuse-ops.json"));
        }
    });
}


// ---- 桌面 shell（D15）：进程内只读 HTTP + 随机端口 + token ----
//
// 只服务 /usr/share/ai-host/ui 白名单静态文件；/api/tasks 必须带 token。
// 不是通用 web server：没有目录穿越、没有 POST、没有外部资源。

fn ui_root() -> PathBuf {
    PathBuf::from("/usr/share/ai-host/ui")
}

fn url_decode(s: &str) -> String {
    let mut out = String::new();
    let b = s.as_bytes();
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() {
            if let Ok(v) = u8::from_str_radix(&s[i + 1..i + 3], 16) {
                out.push(v as char);
                i += 3;
                continue;
            }
        }
        out.push(b[i] as char);
        i += 1;
    }
    out
}

fn ui_token_new() -> String {
    use std::io::Read;
    let mut buf = [0u8; 16];
    if let Ok(mut f) = std::fs::File::open("/dev/urandom") {
        if f.read_exact(&mut buf).is_err() {
            return format!("{:016x}", now_secs());
        }
    } else {
        return format!("{:016x}", now_secs());
    }
    buf.iter().map(|b| format!("{b:02x}")).collect()
}

/// 单个任务的 HTTP 投影（`/api/tasks` 列表项与 `/api/task` 详情共用）。
///
/// 只投影「给界面看」的字段：`approval.token` / `handoff_token` 永远不出现在这里。
/// 需要令牌才能做的人的动作（approve / takeover / handback）由服务端读 state.json 代填。
fn task_http_doc(name: &str, st: &serde_json::Value, now: i64) -> serde_json::Value {
    let state = st.get("state").and_then(|v| v.as_str()).unwrap_or("running").to_string();
    let created = st.get("created_at").and_then(|v| v.as_i64()).unwrap_or(now);
    // 上游 taskNew 落盘写的是 goal（兼容老字段 prompt）；以前 UI 读 prompt 永远是空
    let goal = st
        .get("goal")
        .or_else(|| st.get("prompt"))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let mut doc = serde_json::json!({
        "id": name,
        "label": st.get("label").cloned().unwrap_or(serde_json::json!("TASK")),
        "state": state,
        "step": st.get("step").cloned().unwrap_or(serde_json::json!("0/0")),
        "elapsed_sec": (now - created).max(0),
        "created_at": created,
        "updated_at": st.get("updated_at").and_then(|v| v.as_i64()).unwrap_or(created),
        "goal": goal,
        "prompt": goal,
        "kind": st.get("kind").cloned().unwrap_or(serde_json::json!("files")),
        "level": st.get("level").cloned().unwrap_or(serde_json::json!("L1")),
        // 任务窗要显示「允许读取范围」和「保存位置」，都是真实字段，不做前端拼凑
        "scopes": st.get("scopes").cloned().unwrap_or(serde_json::json!([])),
        "results_dir": format!("/work/{name}/results"),
    });
    // 步骤：state.json 里有 steps 就用真的；stage 从 "0/3" 解析出来给任务窗画进度
    if let Some(steps) = st.get("steps").and_then(|v| v.as_array()) {
        let arr: Vec<serde_json::Value> = steps.iter().filter(|v| v.is_string()).cloned().collect();
        if !arr.is_empty() {
            doc["steps"] = serde_json::Value::Array(arr);
        }
    }
    if let Some(step) = st.get("step").and_then(|v| v.as_str()) {
        let mut it = step.split('/');
        if let (Some(c), Some(t)) = (
            it.next().and_then(|v| v.trim().parse::<u64>().ok()),
            it.next().and_then(|v| v.trim().parse::<u64>().ok()),
        ) {
            doc["stage"] = serde_json::json!(c);
            doc["stage_total"] = serde_json::json!(t);
        }
    }
    // handoff：页面只需要域名/原因/时间线，handoff_token 不外带
    let mut has_handoff = false;
    if let Some(h) = st.get("handoff").and_then(|v| v.as_object()) {
        let mut out = serde_json::Map::new();
        for k in ["tab_origin", "reason", "requested_at", "taken_at", "returned_at"] {
            if let Some(v) = h.get(k) {
                out.insert(k.to_string(), v.clone());
            }
        }
        has_handoff = out
            .get("tab_origin")
            .and_then(|v| v.as_str())
            .map(|s| !s.is_empty())
            .unwrap_or(false);
        if !out.is_empty() {
            doc["tab_origin"] = out.get("tab_origin").cloned().unwrap_or(serde_json::json!(""));
            doc["handoff"] = serde_json::Value::Object(out);
        }
    }
    // approval：只投影状态与范围；token 不出 HTTP（/api/ctl 的 approve 由服务端代填 req_id）
    let mut approval_pending = false;
    if let Some(a) = st.get("approval").and_then(|v| v.as_object()) {
        let expires_at = a.get("expires_at").and_then(|v| v.as_i64()).unwrap_or(0);
        let approved_at = a.get("approved_at").and_then(|v| v.as_i64());
        let ap_state = if approved_at.is_some() {
            "approved"
        } else if expires_at > 0 && now > expires_at {
            "expired"
        } else {
            approval_pending = true;
            "pending"
        };
        let mut out = serde_json::Map::new();
        out.insert("state".into(), serde_json::json!(ap_state));
        for k in ["scopes", "ttl_s", "requested_at", "expires_at", "approved_at", "approved_scopes"] {
            if let Some(v) = a.get(k) {
                out.insert(k.to_string(), v.clone());
            }
        }
        doc["approval"] = serde_json::Value::Object(out);
    }
    // 当前状态下人（界面）可执行的动作，顺序即推荐展示顺序；与 workspaced 的 TASK_TRANSITIONS 对齐。
    let actions: Vec<&str> = match state.as_str() {
        "waiting" => {
            let mut v = Vec::new();
            if !has_handoff {
                if approval_pending {
                    v.push("approve");
                }
                v.push("takeover");
            } else {
                v.push("takeover");
            }
            v.push("stop");
            v
        }
        "running" => vec!["pause", "takeover", "complete", "stop"],
        "paused" => vec!["resume", "takeover", "complete", "stop"],
        "manual" => vec!["handback", "complete", "stop"],
        _ => Vec::new(),
    };
    doc["actions"] = serde_json::json!(actions);
    doc["has_handoff"] = serde_json::json!(has_handoff);
    doc
}

/// `/api/tasks`：六态计数 + 任务列表（真读 /var/lib/ai-host/tasks/*/state.json）
fn ui_tasks_json() -> Vec<u8> {
    let mut counts: std::collections::BTreeMap<String, u64> = std::collections::BTreeMap::new();
    for st in ["waiting", "running", "paused", "manual", "done", "cancelled"] {
        counts.insert(st.to_string(), 0u64);
    }
    let mut waiting_approval = 0u64;
    let mut waiting_handoff = 0u64;
    let mut tasks = Vec::new();
    let now = now_secs();
    for name in task_names() {
        if let Some(st) = task_state_raw(&name) {
            let doc = task_http_doc(&name, &st, now);
            let state = doc["state"].as_str().unwrap_or("running").to_string();
            *counts.entry(state.clone()).or_insert(0) += 1;
            if state == "waiting" {
                if doc["has_handoff"].as_bool().unwrap_or(false) {
                    waiting_handoff += 1;
                } else {
                    waiting_approval += 1;
                }
            }
            tasks.push(doc);
        }
    }
    tasks.sort_by(|a, b| b["elapsed_sec"].as_i64().cmp(&a["elapsed_sec"].as_i64()));
    let doc = serde_json::json!({
        "states": {
            "waiting": counts.get("waiting").unwrap_or(&0),
            "running": counts.get("running").unwrap_or(&0),
            "paused": counts.get("paused").unwrap_or(&0),
            "manual": counts.get("manual").unwrap_or(&0),
            "done": counts.get("done").unwrap_or(&0),
            "cancelled": counts.get("cancelled").unwrap_or(&0),
        },
        // waiting 拆成两种语义：待批准（无 handoff）/ 等你确认（AI 已请求交接）
        "waiting_approval": waiting_approval,
        "waiting_handoff": waiting_handoff,
        "tasks": tasks,
        "updated_at": now,
        "tz": local_tz_name(),
    });
    serde_json::to_vec(&doc).unwrap_or_else(|_| b"{}".to_vec())
}

/// /api/apps：开始菜单 / 桌面图标的应用来源——真扫 /usr/share/applications/*.desktop，
/// 不写死清单。只取 Name/Name[zh_CN]/Icon/Exec/Categories，过滤 NoDisplay/Hidden。
fn scan_apps() -> Vec<(String, String, String, String, String)> {
    let mut out = Vec::new();
    for dir in ["/usr/share/applications", "/usr/local/share/applications"] {
        let rd = match std::fs::read_dir(dir) {
            Ok(rd) => rd,
            Err(_) => continue,
        };
        for e in rd.flatten() {
            let p = e.path();
            if p.extension().and_then(|s| s.to_str()) != Some("desktop") {
                continue;
            }
            let text = match std::fs::read_to_string(&p) {
                Ok(t) => t,
                Err(_) => continue,
            };
            let (mut name, mut name_zh, mut icon, mut exec, mut cats) = (
                String::new(), String::new(), String::new(), String::new(), String::new(),
            );
            let mut hidden = false;
            for line in text.lines() {
                let line = line.trim();
                if line.starts_with('#') {
                    continue;
                }
                let (k, v) = match line.split_once('=') {
                    Some(kv) => kv,
                    None => continue,
                };
                let v = v.trim();
                match k {
                    "Name" => name = v.to_string(),
                    "Name[zh_CN]" => name_zh = v.to_string(),
                    "Icon" => icon = v.to_string(),
                    "Exec" => exec = v.to_string(),
                    "Categories" => cats = v.to_string(),
                    "NoDisplay" | "Hidden" => {
                        if v.eq_ignore_ascii_case("true") {
                            hidden = true;
                        }
                    }
                    _ => {}
                }
            }
            if hidden || exec.is_empty() {
                continue;
            }
            let display = if name_zh.is_empty() { name } else { name_zh };
            if display.is_empty() {
                continue;
            }
            // Exec 里的 %U/%f/%i 是字段码，启动时要去掉
            let clean: Vec<&str> = exec.split_whitespace().filter(|t| !t.starts_with('%')).collect();
            if clean.is_empty() {
                continue;
            }
            let category = if cats.contains("Office") {
                "办公"
            } else if cats.contains("Graphics")
                || cats.contains("AudioVideo")
                || cats.contains("Development")
                || cats.contains("Education")
            {
                "创作"
            } else {
                "系统"
            };
            let id = p.file_name().unwrap_or_default().to_string_lossy().to_string();
            out.push((id, display, icon, clean.join(" "), category.to_string()));
        }
    }
    out.sort_by(|a, b| a.4.cmp(&b.4).then(a.1.cmp(&b.1)));
    out
}

fn ui_apps_json() -> Vec<u8> {
    let apps: Vec<serde_json::Value> = scan_apps()
        .into_iter()
        .map(|(id, name, icon, exec, category)| {
            serde_json::json!({"id": id, "name": name, "icon": icon, "exec": exec, "category": category})
        })
        .collect();
    serde_json::to_vec(&serde_json::json!({"ok": true, "apps": apps})).unwrap_or_else(|_| b"{}".to_vec())
}

/// /api/panel：开合桌面面板（Chromium 浮动窗口）。op = expand | collapse | toggle。
///
/// 几何逻辑不在这里：唯一实现在 `/usr/local/lib/ai-host/ai-panel.sh`（四步固定顺序：
/// fullscreen disable → floating enable → resize set → move）。这里只做白名单校验、
/// 以 ai-shell 身份调用，并把脚本打印的 JSON（含 sway 树里的真实 rect）原样回给调用方。
/// 这样改几何不用重打镜像也不用重启这个进程，热注入一个 shell 脚本就够（≤90 秒/轮）。
fn panel_ctl(op: &str) -> Vec<u8> {
    if !matches!(op, "expand" | "collapse" | "toggle") {
        return b"{\"ok\":false,\"error\":\"op must be expand|collapse|toggle\"}".to_vec();
    }
    let script = format!("/usr/local/lib/ai-host/ai-panel.sh {op}");
    match std::process::Command::new("su").args(["-s", "/bin/bash", "ai-shell", "-c", &script]).output() {
        Ok(o) => {
            let s = String::from_utf8_lossy(&o.stdout).trim().to_string();
            if s.starts_with('{') {
                s.into_bytes()
            } else {
                // 脚本没按契约输出 JSON：保留原始 stderr/stdout 便于定位，但错误码统一
                let detail = if s.is_empty() {
                    String::from_utf8_lossy(&o.stderr).trim().to_string()
                } else {
                    s
                };
                serde_json::to_vec(&serde_json::json!({
                    "ok": false, "error": "PANEL_SCRIPT_FAILED", "detail": detail
                }))
                .unwrap_or_else(|_| b"{}".to_vec())
            }
        }
        Err(e) => format!("{{\"ok\":false,\"error\":\"spawn failed: {e}\"}}").into_bytes(),
    }
}

/// /api/launch：从开始菜单/桌面图标启动应用。只允许启动扫描到的 .desktop 条目，
/// 不接受任意命令（白名单就是 scan_apps 的结果），并且以 ai-shell 身份在 sway 会话里起。
fn ui_launch(id: &str) -> Vec<u8> {
    let hit = scan_apps().into_iter().find(|a| a.0 == id);
    let Some((aid, aname, _icon, exec, _cat)) = hit else {
        return b"{\"ok\":false,\"error\":\"APP_NOT_FOUND\"}".to_vec();
    };
    if let Some(bin) = exec.split_whitespace().next() {
        if !std::path::Path::new(bin).is_absolute()
            && std::process::Command::new("sh")
                .args(["-c", &format!("command -v '{}'", bin.replace('\'', ""))])
                .output()
                .map(|o| !o.status.success())
                .unwrap_or(true)
        {
            return serde_json::to_vec(&serde_json::json!({
                "ok": false, "error": "BINARY_NOT_INSTALLED", "app": aname, "cmd": exec
            }))
            .unwrap_or_else(|_| b"{}".to_vec());
        }
    }
    let log = format!("/tmp/app-{}.log", aid.replace('/', "_"));
    let cmd = format!(
        "export HOME=/var/lib/ai-shell XDG_RUNTIME_DIR=/run/ai-shell WAYLAND_DISPLAY=wayland-1; \
         setsid {} >{log} 2>&1 < /dev/null &",
        exec
    );
    let spawned = std::process::Command::new("su")
        .args(["-s", "/bin/bash", "ai-shell", "-c", &cmd])
        .spawn()
        .is_ok();
    if spawned {
        // AI 胶囊（收起态的面板窗口）是 AI 唯一的常驻入口，新应用窗口会把它盖住。
        // 方案②（Chief 允许的退路）：每次启动后把它 raise 到栈顶（focus，但不 warp 指针）。
        // 方案①（做成独立的 layer-shell overlay 客户端）记进桌面层下一轮。
        let raise = "export XDG_RUNTIME_DIR=/run/ai-shell; \
                     S=$(ls /run/ai-shell/sway-ipc.*.sock 2>/dev/null | head -1); \
                     [ -n \"$S\" ] && SWAYSOCK=$S swaymsg -t command '[app_id=\"chrome-.*\"] focus' >/dev/null 2>&1; true";
        let _ = std::process::Command::new("su")
            .args(["-s", "/bin/bash", "ai-shell", "-c", raise])
            .output();
    }
    serde_json::to_vec(&serde_json::json!({
        "ok": spawned, "app": aname, "id": aid, "cmd": exec, "log": log
    }))
    .unwrap_or_else(|_| b"{}".to_vec())
}

/// /api/search?q=：开始菜单的搜索框。应用走 scan_apps（内存扫描 .desktop），
/// 文件走已有的 /ai/files/query DSL（ai-workspaced 内存索引，不扫盘）。
fn ui_search_json(q: &str) -> Vec<u8> {
    let needle = q.trim().to_lowercase();
    let mut apps = Vec::new();
    if !needle.is_empty() {
        for (id, name, icon, exec, category) in scan_apps() {
            let hit = name.to_lowercase().contains(&needle)
                || id.to_lowercase().contains(&needle)
                || exec.to_lowercase().contains(&needle);
            if hit {
                apps.push(serde_json::json!({
                    "id": id, "name": name, "icon": icon, "exec": exec, "category": category
                }));
            }
            if apps.len() >= 12 {
                break;
            }
        }
    }
    let mut files: Vec<serde_json::Value> = Vec::new();
    if needle.len() >= 2 {
        let doc = serde_json::json!({
            "path_prefix": "/work/", "name_glob": format!("*{needle}*"), "kind": "file", "limit": 20
        });
        if let Some(s) = query_files(doc) {
            if let Ok(v) = serde_json::from_slice::<serde_json::Value>(&s) {
                for key in ["items", "results", "entries"] {
                    if let Some(arr) = v.get(key).and_then(|x| x.as_array()) {
                        for it in arr.iter().take(10) {
                            files.push(it.clone());
                        }
                        break;
                    }
                }
            }
        }
    }
    serde_json::to_vec(&serde_json::json!({
        "ok": true, "query": q, "apps": apps, "files": files
    }))
    .unwrap_or_else(|_| b"{}".to_vec())
}

/// 「AI 对话框」的一句话提示词 → 合法的任务短标签（workspaced 要求 ^[A-Z0-9_]{1,32}$）。
fn task_label_from_prompt(prompt: &str) -> String {
    let up: String = prompt
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .map(|c| c.to_ascii_uppercase())
        .take(24)
        .collect();
    if !up.is_empty() {
        return up;
    }
    // 中文/符号提示词没有 ASCII 字母：用 FNV-1a 短哈希做稳定短标签
    let mut h: u32 = 0x811c_9dc5;
    for b in prompt.as_bytes() {
        h ^= *b as u32;
        h = h.wrapping_mul(0x0100_0193);
    }
    format!("AI_{:08X}", h)
}

/// POST /api/task_new：开始菜单里的「AI 对话框」提交任务（同 /ai/tasks/new 契约）。
/// 必填 prompt；可选 label / kind / level / scopes（人点选的可读范围）/ ttl_s / result_dir。
fn ui_task_new(doc: &serde_json::Value) -> Vec<u8> {
    let prompt = doc
        .get("prompt")
        .or_else(|| doc.get("goal"))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();
    if prompt.is_empty() {
        return b"{\"ok\":false,\"error\":\"prompt required\"}".to_vec();
    }
    if prompt.chars().count() > 20_000 {
        return b"{\"ok\":false,\"error\":\"prompt too long (max 20000 chars)\"}".to_vec();
    }
    let label = doc
        .get("label")
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_uppercase())
        .filter(|s| {
            !s.is_empty()
                && s.len() <= 32
                && s.chars().all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_')
        })
        .unwrap_or_else(|| task_label_from_prompt(&prompt));
    let kind = doc
        .get("kind")
        .and_then(|v| v.as_str())
        .filter(|k| ["files", "browser", "shell", "mixed"].contains(k))
        .unwrap_or("browser");
    let scopes: Vec<String> = doc
        .get("scopes")
        .and_then(|v| v.as_array())
        .map(|a| {
            a.iter()
                .filter_map(|x| x.as_str())
                .take(50)
                .map(|s| s.chars().take(512).collect::<String>())
                .collect()
        })
        .unwrap_or_default();
    let ttl_s = doc.get("ttl_s").and_then(|v| v.as_u64()).unwrap_or(900).clamp(60, 3600);
    let mut payload = serde_json::json!({
        "label": &label,
        "prompt": &prompt,
        "kind": kind,
        "scopes": scopes,
        "ttl_s": ttl_s,
    });
    if let Some(level) = doc
        .get("level")
        .and_then(|v| v.as_str())
        .filter(|l| *l == "L1" || *l == "L2")
    {
        payload["level"] = serde_json::Value::String(level.to_string());
    }
    if let Some(rd) = doc.get("result_dir").and_then(|v| v.as_str()) {
        if !rd.is_empty() && rd.len() <= 512 && rd.starts_with("/work/") {
            payload["result_dir"] = serde_json::Value::String(rd.to_string());
        }
    }
    let payload = payload.to_string();
    // 经临时文件写进 /ai/tasks/new：提示词里带单引号/换行/百分号也不会被 shell 剥掉
    let tmp = format!("/run/ai-host/task-new-{}.json", ui_token_new());
    if std::fs::write(&tmp, payload.as_bytes()).is_err() {
        return b"{\"ok\":false,\"error\":\"TASK_NEW_FAILED\"}".to_vec();
    }
    let script = format!("cat '{tmp}' > /ai/tasks/new && sleep 0.2 && cat /ai/tasks/new; rm -f '{tmp}'");
    let out = std::process::Command::new("sh").args(["-c", &script]).output();
    match out {
        Ok(o) if o.status.success() => {
            let reply = String::from_utf8_lossy(&o.stdout).to_string();
            let rj = serde_json::from_str::<serde_json::Value>(&reply).ok();
            let tid = rj
                .as_ref()
                .and_then(|v| v.get("task_id"))
                .and_then(|x| x.as_str())
                .unwrap_or("")
                .to_string();
            let ok = !tid.is_empty();
            let mut out = serde_json::json!({
                "ok": ok, "prompt": &prompt, "task_id": tid, "label": &label, "reply": reply.trim()
            });
            if !ok {
                out["error"] = serde_json::json!(rj
                    .as_ref()
                    .and_then(|v| v.get("error"))
                    .and_then(|x| x.as_str())
                    .unwrap_or("TASK_NEW_REJECTED"));
            }
            serde_json::to_vec(&out).unwrap_or_else(|_| b"{}".to_vec())
        }
        _ => b"{\"ok\":false,\"error\":\"TASK_NEW_FAILED\"}".to_vec(),
    }
}

fn ui_spaces_json() -> Vec<u8> {
    // 直接读 ai-browserd 落盘的 pool.json（真数据，不做二次加工）
    let p = "/var/lib/ai-host/browser/pool.json";
    match std::fs::read(p) {
        Ok(b) => b,
        Err(_) => b"{\"spaces\":[]}".to_vec(),
    }
}

/// /api/results：桌面「项目资料」页——真读 /var/lib/ai-host/work/<task_id>/results/ 下的文件。
/// 直接读后端目录而不是 /work，避免 fuse 自读自。
/// 本机局域网 IPv4（给远程控制台显示用）
fn local_ip() -> String {
    std::process::Command::new("sh")
        .arg("-c")
        .arg("ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.*src \\([0-9.]*\\).*/\\1/p' | head -1")
        .output()
        .ok()
        .and_then(|o| String::from_utf8(o.stdout).ok())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "127.0.0.1".to_string())
}

/// /api/mcp：把 ai-remote 写好的 /run/ai-host/mcp.json（屏幕那一行 + 二维码 SVG）原样交给桌面 shell。
fn ui_mcp_json() -> Vec<u8> {
    match std::fs::read_to_string("/run/ai-host/mcp.json") {
        Ok(t) if !t.trim().is_empty() => t.into_bytes(),
        _ => b"{\"ok\":false,\"error\":\"MCP_NOT_READY\"}".to_vec(),
    }
}

/// /api/pair：远程控制台的 6 位配对码，5 分钟有效，过期自动换新的
fn pair_json() -> serde_json::Value {
    let p = "/run/ai-host/pair.json";
    let now = now_secs() as i64;
    if let Ok(t) = std::fs::read_to_string(p) {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(&t) {
            if v.get("expires").and_then(|x| x.as_i64()).unwrap_or(0) > now {
                return serde_json::json!({
                    "code": v.get("code").cloned().unwrap_or(serde_json::json!("")),
                    "expires": v.get("expires").cloned().unwrap_or(serde_json::json!(0)),
                    "ip": local_ip(),
                    "port": 8080,
                    "url": format!("http://{}:8080", local_ip()),
                });
            }
        }
    }
    let seed = (now as u64)
        .wrapping_mul(6364136223846793005)
        .wrapping_add(std::process::id() as u64)
        .wrapping_add((now as u64) >> 7)
        .wrapping_add(std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.subsec_nanos() as u64)
            .unwrap_or(0));
    let code = format!("{:06}", seed % 1_000_000);
    let expires = now + 300;
    let doc = serde_json::json!({"code": code, "expires": expires});
    if let Ok(mut f) = std::fs::File::create(p) {
        use std::io::Write;
        let _ = f.write_all(doc.to_string().as_bytes());
    }
    let _ = std::fs::set_permissions(p, std::os::unix::fs::PermissionsExt::from_mode(0o600));
    let ip = local_ip();
    serde_json::json!({
        "code": code, "expires": expires, "ip": ip, "port": 8080,
        "url": format!("http://{ip}:8080"),
    })
}

/// 本机时区名（给桌面 shell 的时钟用；VM 时区没设时前端就退回本地时间）
fn local_tz_name() -> String {
    if let Ok(s) = std::fs::read_to_string("/etc/timezone") {
        let t = s.trim().to_string();
        if !t.is_empty() {
            return t;
        }
    }
    if let Ok(l) = std::fs::read_link("/etc/localtime") {
        let s = l.to_string_lossy().to_string();
        if let Some(i) = s.find("zoneinfo/") {
            return s[i + "zoneinfo/".len()..].to_string();
        }
    }
    "UTC".to_string()
}

/// /api/icon?id=xxx.desktop：把 .desktop 里的 Icon= 解析成真实图片文件
/// 找不到返回 404（前端保留首字母占位，不阻塞渲染）
fn ui_icon_bytes(id: &str) -> Option<(&'static str, Vec<u8>)> {
    if id.is_empty() || id.contains('/') || id.contains("..") {
        return None;
    }
    let mut icon = String::new();
    for dir in ["/usr/share/applications", "/usr/local/share/applications"] {
        let p = format!("{dir}/{id}");
        if let Ok(text) = std::fs::read_to_string(&p) {
            for line in text.lines() {
                if let Some(v) = line.trim().strip_prefix("Icon=") {
                    icon = v.trim().to_string();
                    break;
                }
            }
            if !icon.is_empty() {
                break;
            }
        }
    }
    if icon.is_empty() {
        return None;
    }
    let mut names: Vec<String> = vec![icon.clone()];
    if let Some(base) = icon.rsplit('/').next() {
        names.push(base.to_string());
    }
    let sizes = ["256x256", "128x128", "64x64", "48x48", "scalable", "32x32"];
    for n in &names {
        for ext in ["png", "svg", "xpm"] {
            for s in &sizes {
                for theme in ["hicolor", "Adwaita", "breeze", "Papirus"] {
                    let p = format!("/usr/share/icons/{theme}/{s}/apps/{n}.{ext}");
                    if let Ok(b) = std::fs::read(&p) {
                        let ct = match ext {
                            "svg" => "image/svg+xml",
                            "xpm" => "image/x-xpixmap",
                            _ => "image/png",
                        };
                        return Some((ct, b));
                    }
                }
            }
            let p = format!("/usr/share/pixmaps/{n}.{ext}");
            if let Ok(b) = std::fs::read(&p) {
                let ct = match ext {
                    "svg" => "image/svg+xml",
                    "xpm" => "image/x-xpixmap",
                    _ => "image/png",
                };
                return Some((ct, b));
            }
        }
    }
    // 兜底：系统自带的 PNG（os-image/ui/icons/<Icon 名>.png）。
    // 为什么要这一步：镜像里 `system-file-manager`（文件管理器）和 `user-desktop`（桌面偏好设置）
    // 只有 SVG，而桌面背景层 ai-desktop 用 tiny-skia 解码、只认 PNG，否则这两个图标会退化
    // 成「文 / 设」字母占位，和 ArtCraft / 终端的真图标一半一半。图标由
    // `tools/ui/make-icons.py` 画（纸色 + 墨色，和主题同色），随 ui 一起发布。
    for n in &names {
        let p = ui_root().join("icons").join(format!("{n}.png"));
        if let Ok(b) = std::fs::read(&p) {
            return Some(("image/png", b));
        }
    }
    None
}

fn ui_results_json(query: &str) -> Vec<u8> {
    const MAX_INLINE: u64 = 8192;
    let want = query
        .split('&')
        .find_map(|kv| kv.strip_prefix("task_id="))
        .map(|v| v.trim().to_string())
        .unwrap_or_default();
    let mut ids: Vec<String> = if want.is_empty() {
        task_names()
    } else {
        vec![want]
    };
    if ids.len() > 1 || ids.first().map(|s| s.is_empty()).unwrap_or(true) {
        // 没指定任务：按 state.json 的修改时间倒序，取第一个有 results 目录的
        ids.sort_by_key(|n| {
            std::fs::metadata(format!("/var/lib/ai-host/tasks/{n}/state.json"))
                .and_then(|m| m.modified())
                .ok()
        });
        ids.reverse();
    }
    for tid in ids {
        if tid.is_empty() || tid.contains('/') || tid.contains("..") {
            continue;
        }
        let dir = format!("/var/lib/ai-host/work/{tid}/results");
        let rd = match std::fs::read_dir(&dir) {
            Ok(rd) => rd,
            Err(_) => continue,
        };
        let mut files = Vec::new();
        for e in rd.flatten() {
            let name = e.file_name().to_string_lossy().to_string();
            let meta = match e.metadata() {
                Ok(m) => m,
                Err(_) => continue,
            };
            if !meta.is_file() {
                continue;
            }
            let size = meta.len();
            let content = if size <= MAX_INLINE {
                std::fs::read(e.path())
                    .ok()
                    .and_then(|b| String::from_utf8(b).ok())
            } else {
                None
            };
            files.push(serde_json::json!({
                "name": name, "size": size, "content": content
            }));
        }
        files.sort_by(|a, b| a["name"].as_str().cmp(&b["name"].as_str()));
        let doc = serde_json::json!({
            "ok": true, "task_id": tid, "dir": dir, "files": files
        });
        return serde_json::to_vec(&doc).unwrap_or_else(|_| b"{}".to_vec());
    }
    b"{\"ok\":true,\"task_id\":\"\",\"dir\":\"\",\"files\":[]}".to_vec()
}

/// 结果文件的 Content-Type（只按扩展名白名单；HTML 当纯文本发，防脚本执行）。
fn result_mime(name: &str) -> &'static str {
    let ext = name.rsplit('.').next().unwrap_or("").to_ascii_lowercase();
    match ext.as_str() {
        "txt" | "md" | "log" | "csv" | "tsv" | "yaml" | "yml" | "ini" | "conf" | "sh" | "py"
        | "js" | "jsonl" | "html" | "htm" | "xml" => "text/plain; charset=utf-8",
        "json" => "application/json; charset=utf-8",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "webp" => "image/webp",
        "gif" => "image/gif",
        "svg" => "image/svg+xml",
        "pdf" => "application/pdf",
        _ => "application/octet-stream",
    }
}

/// `/api/result_file?task_id=..&name=..`：按需取结果文件原始字节（前端预览/下载）。
/// 只允许 results 目录下的普通文件：拒绝 `/`、`\`、`..`、隐藏文件，单文件上限 32MB。
fn ui_result_file(task_id: &str, name: &str) -> Option<(&'static str, Vec<u8>)> {
    if task_id.is_empty() || name.is_empty() {
        return None;
    }
    if task_id.contains('/') || task_id.contains('\\') || task_id.contains("..") {
        return None;
    }
    if name.contains('/') || name.contains('\\') || name.contains("..") || name.starts_with('.') {
        return None;
    }
    let p = format!("/var/lib/ai-host/work/{task_id}/results/{name}");
    let meta = std::fs::metadata(&p).ok()?;
    if !meta.is_file() || meta.len() > 32 * 1024 * 1024 {
        return None;
    }
    let bytes = std::fs::read(&p).ok()?;
    Some((result_mime(name), bytes))
}

/// `/api/task?id=..`：单个任务详情 = 列表项字段 + history + 日志末尾 + 结果文件清单。
fn ui_task_detail_json(id: &str) -> Option<Vec<u8>> {
    if id.is_empty() || id.contains('/') || id.contains('\\') || id.contains("..") {
        return None;
    }
    let st = task_state_raw(id)?;
    let now = now_secs();
    let mut doc = task_http_doc(id, &st, now);
    let history: Vec<serde_json::Value> = st
        .get("history")
        .and_then(|v| v.as_array())
        .map(|h| h.iter().rev().take(50).rev().cloned().collect())
        .unwrap_or_default();
    doc["history"] = serde_json::Value::Array(history);
    // 日志末尾（最多 16KB）；全文仍走 FUSE /ai/tasks/<id>/log
    let log_path = tasks_root().join(id).join("log.txt");
    match std::fs::read(&log_path) {
        Ok(bytes) => {
            let start = bytes.len().saturating_sub(16 * 1024);
            doc["log_tail"] = serde_json::Value::String(String::from_utf8_lossy(&bytes[start..]).to_string());
            doc["log_bytes"] = serde_json::json!(bytes.len());
        }
        Err(_) => {
            doc["log_tail"] = serde_json::Value::String(String::new());
            doc["log_bytes"] = serde_json::json!(0);
        }
    }
    // 结果文件清单（不带正文；正文按需走 /api/results 或 /api/result_file）
    let mut files = Vec::new();
    if let Ok(rd) = std::fs::read_dir(format!("/var/lib/ai-host/work/{id}/results")) {
        for e in rd.flatten() {
            if let Ok(meta) = e.metadata() {
                if meta.is_file() {
                    let name = e.file_name().to_string_lossy().to_string();
                    files.push(serde_json::json!({
                        "name": name,
                        "size": meta.len(),
                        "content_type": result_mime(&name),
                    }));
                }
            }
        }
    }
    files.sort_by(|a, b| a["name"].as_str().cmp(&b["name"].as_str()));
    doc["results"] = serde_json::Value::Array(files);
    serde_json::to_vec(&serde_json::json!({"ok": true, "task": doc, "updated_at": now})).ok()
}

/// `/api/system`：给桌面「系统」页的只读快照（/ai/system/{info,power,network} 的同一份数据源）。
fn ui_system_json() -> Vec<u8> {
    let doc = serde_json::json!({
        "ok": true,
        "info": system_info(),
        "power": system_power(),
        "network": system_network(),
        "tz": local_tz_name(),
        "updated_at": now_secs(),
    });
    serde_json::to_vec(&doc).unwrap_or_else(|_| b"{}".to_vec())
}

/// workspaced 的错误回复是 `{"error":"..."}`（没有 ok 字段）；
/// HTTP 层统一补成 `{"ok":false,"error":"..."}`，前端只认 `j.ok === true` 即可。
fn normalize_ws_reply(r: String) -> Vec<u8> {
    match serde_json::from_str::<serde_json::Value>(&r) {
        Ok(mut v) => {
            if v.get("ok").is_none() {
                if let Some(obj) = v.as_object_mut() {
                    let failed = obj.contains_key("error");
                    obj.insert("ok".to_string(), serde_json::Value::Bool(!failed));
                }
            }
            serde_json::to_vec(&v).unwrap_or_else(|_| r.into_bytes())
        }
        Err(_) => r.into_bytes(),
    }
}

/// 以「人」（本地桌面 UI，已过 X-Ai-Token 校验）身份执行一次任务动作。
/// 审批令牌 / handoff_token 只在服务端从 state.json 读取并代填，页面永远拿不到它们。
fn human_task_action(task_id: &str, action: &str, tab_origin_in: Option<&str>) -> Vec<u8> {
    let Some(st) = task_state_raw(task_id) else {
        return b"{\"ok\":false,\"error\":\"TASK_NOT_FOUND\"}".to_vec();
    };
    let mut call = serde_json::json!({
        "op": "task_ctl", "task_id": task_id, "action": action, "actor": "human",
    });
    match action {
        "approve" => {
            let tok = st
                .get("approval")
                .and_then(|a| a.get("token"))
                .and_then(|t| t.as_str())
                .unwrap_or("");
            if tok.is_empty() {
                return b"{\"ok\":false,\"error\":\"NO_APPROVAL_PENDING\"}".to_vec();
            }
            call["req_id"] = serde_json::Value::String(tok.to_string());
        }
        "takeover" | "handback" => {
            if let Some(tok) = st.get("handoff_token").and_then(|t| t.as_str()) {
                if !tok.is_empty() {
                    call["token"] = serde_json::Value::String(tok.to_string());
                }
            }
            let from_req = tab_origin_in.map(str::trim).filter(|s| !s.is_empty());
            let from_state = st
                .get("handoff")
                .and_then(|h| h.get("tab_origin"))
                .and_then(|t| t.as_str());
            if let Some(o) = from_req.or(from_state) {
                call["tab_origin"] = serde_json::Value::String(o.to_string());
            }
        }
        _ => {}
    }
    match ws_call(&call.to_string(), Duration::from_secs(20)) {
        Some(r) => normalize_ws_reply(r),
        None => b"{\"ok\":false,\"error\":\"ETIMEDOUT\"}".to_vec(),
    }
}

/// 读完整的一次 HTTP 请求（头 + Content-Length 指定的 body，上限 256KB）。
/// 原来只 read 一次 8192 字节：超过 8KB 的提示词会被截断成非法 JSON。
fn http_read_request(stream: &mut std::net::TcpStream) -> Vec<u8> {
    use std::io::Read;
    let mut buf: Vec<u8> = Vec::new();
    let mut tmp = [0u8; 4096];
    let mut want: Option<usize> = None;
    loop {
        match stream.read(&mut tmp) {
            Ok(0) | Err(_) => break,
            Ok(n) => buf.extend_from_slice(&tmp[..n]),
        }
        if want.is_none() {
            if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                let head = String::from_utf8_lossy(&buf[..pos]).to_ascii_lowercase();
                let cl = head
                    .lines()
                    .find_map(|l| {
                        l.strip_prefix("content-length:")
                            .and_then(|v| v.trim().parse::<usize>().ok())
                    })
                    .unwrap_or(0)
                    .min(256 * 1024);
                want = Some(pos + 4 + cl);
            }
        }
        if let Some(total) = want {
            if buf.len() >= total {
                break;
            }
        }
        if buf.len() > 256 * 1024 + 4096 {
            break;
        }
    }
    buf
}

fn ui_static(name: &str) -> Option<(&'static str, Vec<u8>)> {
    // 白名单：只允许这三个文件，杜绝路径穿越
    let (file, ctype) = match name {
        "index.html" => ("index.html", "text/html; charset=utf-8"),
        "app.css" => ("app.css", "text/css; charset=utf-8"),
        "app.js" => ("app.js", "application/javascript; charset=utf-8"),
        // 页面内拼音兜底的码表（14KB，第一次在输入框打字时才加载，见 app.js 的 loadPinyin）
        "pinyin-table.js" => ("pinyin-table.js", "application/javascript; charset=utf-8"),
        _ => return None,
    };
    let body = std::fs::read(ui_root().join(file)).ok()?;
    Some((ctype, body))
}

fn ui_handle(mut stream: std::net::TcpStream, token: &str) {
    use std::io::Write;
    let raw = http_read_request(&mut stream);
    let req = String::from_utf8_lossy(&raw).to_string();
    let line = req.lines().next().unwrap_or("");
    let mut it = line.split_whitespace();
    let _method = it.next().unwrap_or("GET");
    let target = it.next().unwrap_or("/");
    let (path, query) = target.split_once('?').unwrap_or((target, ""));

    let htok = req
        .lines()
        .find_map(|l| {
            let low = l.to_ascii_lowercase();
            low.strip_prefix("x-ai-token:")
                .map(|_| l["x-ai-token:".len()..].trim().to_string())
        })
        .unwrap_or_default();
    // 只认 X-Ai-Token 头：token 不允许出现在 URL（会进地址栏/历史/referrer）。
    let authed = !token.is_empty() && htok == token;

    // POST /api/handback：旧 UI 的兼容入口（「我来接管」/「交还 AI 继续」共用一个入口）。
    // 按任务当前状态分派：manual → handback；waiting（AI 已停在接管卡）→ takeover。
    // 新前端请用 POST /api/ctl {task_id, op:"takeover"|"handback"}，语义更明确。
    if path == "/api/handback" && _method == "POST" {
        if !authed {
            let h = "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: 34\r\nConnection: close\r\n\r\n{\"error\":\"unauthorized: token required\"}";
            let _ = stream.write_all(h.as_bytes());
            let _ = stream.flush();
            return;
        }
        let body_start = req.find("\r\n\r\n").map(|i| i + 4).unwrap_or(req.len());
        let body = req.get(body_start..).unwrap_or("");
        let doc: serde_json::Value = serde_json::from_str(body).unwrap_or(serde_json::json!({}));
        let task_id = doc.get("task_id").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let tab_origin = doc.get("tab_origin").and_then(|v| v.as_str()).map(|s| s.to_string());
        let resp: Vec<u8> = if task_id.is_empty() {
            b"{\"ok\":false,\"error\":\"task_id required\"}".to_vec()
        } else if let Some(st) = task_state_raw(&task_id) {
            let state = st.get("state").and_then(|v| v.as_str()).unwrap_or("");
            let action = if state == "manual" {
                "handback"
            } else if state == "waiting" {
                "takeover"
            } else {
                ""
            };
            if action.is_empty() {
                serde_json::to_vec(&serde_json::json!({
                    "ok": false, "error": format!("当前状态 {state} 不能接管/交还（只有 waiting / manual 可以）")
                }))
                .unwrap_or_else(|_| b"{}".to_vec())
            } else {
                human_task_action(&task_id, action, tab_origin.as_deref())
            }
        } else {
            b"{\"ok\":false,\"error\":\"TASK_NOT_FOUND\"}".to_vec()
        };
        let head = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            resp.len()
        );
        let _ = stream.write_all(head.as_bytes());
        let _ = stream.write_all(&resp);
        let _ = stream.flush();
        return;
    }

    // POST /api/task_new：开始菜单 AI 对话框提交任务（同 /ai/tasks/new 契约）
    if path == "/api/task_new" && _method == "POST" {
        if !authed {
            let h = "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: 34\r\nConnection: close\r\n\r\n{\"error\":\"unauthorized: token required\"}";
            let _ = stream.write_all(h.as_bytes());
            let _ = stream.flush();
            return;
        }
        let body_start = req.find("\r\n\r\n").map(|i| i + 4).unwrap_or(req.len());
        let doc: serde_json::Value =
            serde_json::from_str(req.get(body_start..).unwrap_or("")).unwrap_or(serde_json::json!({}));
        let resp = ui_task_new(&doc);
        let head = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            resp.len()
        );
        let _ = stream.write_all(head.as_bytes());
        let _ = stream.write_all(&resp);
        let _ = stream.flush();
        return;
    }

    // POST /api/launch：开始菜单/桌面图标启动应用（白名单 = 扫到的 .desktop，不接受任意命令）
    if path == "/api/launch" && _method == "POST" {
        if !authed {
            let h = "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: 34\r\nConnection: close\r\n\r\n{\"error\":\"unauthorized: token required\"}";
            let _ = stream.write_all(h.as_bytes());
            let _ = stream.flush();
            return;
        }
        let body_start = req.find("\r\n\r\n").map(|i| i + 4).unwrap_or(req.len());
        let doc: serde_json::Value =
            serde_json::from_str(req.get(body_start..).unwrap_or("")).unwrap_or(serde_json::json!({}));
        let id = doc.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let resp = ui_launch(id);
        let head = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            resp.len()
        );
        let _ = stream.write_all(head.as_bytes());
        let _ = stream.write_all(&resp);
        let _ = stream.flush();
        return;
    }

    // POST /api/panel：面板开合。面板是那个 Chromium **浮动窗口**（不是全屏桌面），
    // 收起 = 右下角 420×64 的「AI 胶囊」，展开 = 900×620 居中（开始菜单 + AI 对话框）。
    // 这里只做「让 sway 改窗口几何」，UI 布局由页面按自身宽度自适应，不引入新的 UI 框架。
    if path == "/api/panel" && _method == "POST" {
        if !authed {
            let h = "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: 34\r\nConnection: close\r\n\r\n{\"error\":\"unauthorized: token required\"}";
            let _ = stream.write_all(h.as_bytes());
            let _ = stream.flush();
            return;
        }
        let body_start = req.find("\r\n\r\n").map(|i| i + 4).unwrap_or(req.len());
        let doc: serde_json::Value =
            serde_json::from_str(req.get(body_start..).unwrap_or("")).unwrap_or(serde_json::json!({}));
        let op = doc.get("op").and_then(|v| v.as_str()).unwrap_or("");
        let resp = panel_ctl(op);
        let head = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            resp.len()
        );
        let _ = stream.write_all(head.as_bytes());
        let _ = stream.write_all(&resp);
        let _ = stream.flush();
        return;
    }

    // POST /api/ctl：任务窗的动作按钮，全部走 workspaced 的同一套 task_ctl 协议。
    // op ∈ approve|takeover|handback|pause|resume|complete|stop；
    // approve/takeover/handback 需要的令牌（req_id / handoff_token）由服务端从 state.json 代填。
    if path == "/api/ctl" && _method == "POST" {
        if !authed {
            // 没 token 必须是 401（之前这里是 200 + ok:false，curl 断言会误判通过）
            let h = "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: 34\r\nConnection: close\r\n\r\n{\"error\":\"unauthorized: token required\"}";
            let _ = stream.write_all(h.as_bytes());
            let _ = stream.flush();
            return;
        }
        let body_start = req.find("\r\n\r\n").map(|i| i + 4).unwrap_or(req.len());
        let body = req.get(body_start..).unwrap_or("");
        let doc: serde_json::Value = serde_json::from_str(body).unwrap_or(serde_json::json!({}));
        let task_id = doc.get("task_id").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let mut op = doc.get("op").and_then(|v| v.as_str()).unwrap_or("").to_string();
        if op == "cancel" || op == "cancelled" {
            op = "stop".to_string();
        }
        let allowed = ["approve", "takeover", "handback", "pause", "resume", "complete", "stop"];
        let tab_origin = doc.get("tab_origin").and_then(|v| v.as_str()).map(|s| s.to_string());
        let resp: Vec<u8> = if task_id.is_empty() || !allowed.contains(&op.as_str()) {
            b"{\"ok\":false,\"error\":\"task_id/op required (approve|takeover|handback|pause|resume|complete|stop)\"}".to_vec()
        } else if task_state_raw(&task_id).is_none() {
            b"{\"ok\":false,\"error\":\"TASK_NOT_FOUND\"}".to_vec()
        } else {
            human_task_action(&task_id, &op, tab_origin.as_deref())
        };
        let head = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            resp.len()
        );
        let _ = stream.write_all(head.as_bytes());
        let _ = stream.write_all(&resp);
        let _ = stream.flush();
        return;
    }

    let (code, ctype, body): (u16, &str, Vec<u8>) = if path == "/api/tasks" {
        if authed {
            (200, "application/json", ui_tasks_json())
        } else {
            (401, "application/json", b"{\"error\":\"unauthorized: token required\"}".to_vec())
        }
    } else if path == "/api/spaces" {
        if authed {
            (200, "application/json", ui_spaces_json())
        } else {
            (401, "application/json", b"{\"error\":\"unauthorized: token required\"}".to_vec())
        }
    } else if path == "/api/mcp" {
        // 屏幕上的「MCP 接入」一行（地址 + token + 二维码），由 ai-remote 写到 /run/ai-host/mcp.json。
        // 只在 X-Ai-Token 下返回：token 属于本机屏幕，不进 URL、不对外网下发。
        if authed {
            (200, "application/json", ui_mcp_json())
        } else {
            (401, "application/json", b"{\"error\":\"unauthorized: token required\"}".to_vec())
        }
    } else if path == "/api/pair" {
        if authed {
            (
                200,
                "application/json",
                serde_json::to_vec(&pair_json()).unwrap_or_else(|_| b"{}".to_vec()),
            )
        } else {
            (401, "application/json", b"{\"error\":\"unauthorized: token required\"}".to_vec())
        }
    } else if path == "/api/icon" {
        if !authed {
            (401, "application/json", b"{\"error\":\"unauthorized: token required\"}".to_vec())
        } else {
            let id = query
                .split('&')
                .find_map(|kv| kv.strip_prefix("id="))
                .unwrap_or("")
                .to_string();
            match ui_icon_bytes(&id) {
                Some((ct, body)) => (200, ct, body),
                None => (404, "application/json", b"{\"error\":\"no icon\"}".to_vec()),
            }
        }
    } else if path == "/api/results" {
        if authed {
            (200, "application/json", ui_results_json(query))
        } else {
            (401, "application/json", b"{\"error\":\"unauthorized: token required\"}".to_vec())
        }
    } else if path == "/api/task" {
        if !authed {
            (401, "application/json", b"{\"error\":\"unauthorized: token required\"}".to_vec())
        } else {
            let id = query
                .split('&')
                .find_map(|kv| kv.strip_prefix("id="))
                .map(url_decode)
                .unwrap_or_default();
            match ui_task_detail_json(&id) {
                Some(body) => (200, "application/json", body),
                None => (404, "application/json", b"{\"ok\":false,\"error\":\"TASK_NOT_FOUND\"}".to_vec()),
            }
        }
    } else if path == "/api/result_file" {
        if !authed {
            (401, "application/json", b"{\"error\":\"unauthorized: token required\"}".to_vec())
        } else {
            let get = |k: &str| query.split('&').find_map(|kv| kv.strip_prefix(k)).map(url_decode);
            let task_id = get("task_id=").unwrap_or_default();
            let name = get("name=").unwrap_or_default();
            match ui_result_file(&task_id, &name) {
                Some((ct, body)) => (200, ct, body),
                None => (404, "application/json", b"{\"ok\":false,\"error\":\"FILE_NOT_FOUND\"}".to_vec()),
            }
        }
    } else if path == "/api/system" {
        if authed {
            (200, "application/json", ui_system_json())
        } else {
            (401, "application/json", b"{\"error\":\"unauthorized: token required\"}".to_vec())
        }
    } else if path == "/api/apps" {
        if authed {
            (200, "application/json", ui_apps_json())
        } else {
            (401, "application/json", b"{\"error\":\"unauthorized: token required\"}".to_vec())
        }
    } else if path == "/api/search" {
        if authed {
            // query 是 "q=term&x=1" 这种形式，只取 q=（之前直接把整串当关键词，搜索永远空）
            let needle = query
                .split('&')
                .find_map(|kv| kv.strip_prefix("q="))
                .unwrap_or("");
            (200, "application/json", ui_search_json(&url_decode(needle)))
        } else {
            (401, "application/json", b"{\"error\":\"unauthorized: token required\"}".to_vec())
        }
    } else if let Some((ct, mut body)) = ui_static(if path == "/" { "index.html" } else { path.trim_start_matches('/') }) {
        // 首屏把 token 注入页面（127.0.0.1 只读、随机端口、no-store），
        // 页面立刻搬进 sessionStorage 并抹掉全局；URL 里永远没有 token。
        if path == "/" || path == "/index.html" {
            let br_port = std::fs::read_to_string("/run/ai-host/browserd.port")
                .map(|v| v.trim().to_string()).unwrap_or_default();
            let br_tok = std::fs::read_to_string("/run/ai-host/browserd.token")
                .map(|v| v.trim().to_string()).unwrap_or_default();
            let html = String::from_utf8_lossy(&body)
                .replace("__AI_TOKEN_VALUE__", token)
                .replace("__BR_PORT__", &br_port)
                .replace("__BR_TOKEN__", &br_tok);
            body = html.into_bytes();
        }
        (200, ct, body)
    } else {
        (404, "application/json", b"{\"error\":\"not found\"}".to_vec())
    };

    // 安全响应头（DESKTOP-UI §6）：HTML 只允许同源脚本/样式与本地 blob，禁一切外链；
    // 允许 127.0.0.1 任意端口是给浏览器池帧流（/frame，另一个本地随机端口）用。
    let csp = if ctype.starts_with("text/html") {
        "Content-Security-Policy: default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self'; connect-src 'self' http://127.0.0.1:*; base-uri 'none'; form-action 'none'; frame-ancestors 'none'\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n"
    } else {
        "X-Content-Type-Options: nosniff\r\n"
    };
    let head = format!(
        "HTTP/1.1 {code} {}\r\nContent-Type: {ctype}\r\n{csp}Content-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        if code == 200 { "OK" } else if code == 401 { "Unauthorized" } else { "Not Found" },
        body.len()
    );
    let _ = stream.write_all(head.as_bytes());
    let _ = stream.write_all(&body);
    let _ = stream.flush();
}

fn ui_server() {
    let listener = match std::net::TcpListener::bind("127.0.0.1:0") {
        Ok(l) => l,
        Err(e) => {
            eprintln!("ui: bind 失败: {e}");
            return;
        }
    };
    let port = listener.local_addr().map(|a| a.port()).unwrap_or(0);
    let token = ui_token_new();
    let _ = std::fs::create_dir_all("/run/ai-host");
    let _ = std::fs::write("/run/ai-host/ui.port", format!("{port}\n"));
    let _ = std::fs::write("/run/ai-host/ui.token", format!("{token}\n"));
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions("/run/ai-host/ui.token", std::fs::Permissions::from_mode(0o600));
    }
    eprintln!(
        "ui: 桌面 shell http://127.0.0.1:{port}/（token 在 /run/ai-host/ui.token，仅 X-Ai-Token 头；root={}）",
        ui_root().display()
    );
    // 每连接一个短命线程即可；显式给小栈（512KB），accept 线程 256KB：
    // 默认 2MB 虚拟栈在 4GB 老机上没意义，也省掉大栈映射的页表/清零开销。
    let _ = std::thread::Builder::new()
        .name("ui-accept".into())
        .stack_size(256 * 1024)
        .spawn(move || {
            for stream in listener.incoming().flatten() {
                let tok = token.clone();
                let _ = std::thread::Builder::new()
                    .name("ui-http".into())
                    .stack_size(512 * 1024)
                    .spawn(move || ui_handle(stream, &tok));
            }
        });
}

// ---- 生命周期：信号 → 优雅卸载 → 退出 ----
//
// 背景：ai-fused 被 kill -9 / SIGTERM 直接退进程时，/ai 与 /work 会留下
// "Transport endpoint is not connected" 的死挂载，下一次启动的 mkdir 失败，
// systemd 无限重启。这里用自管道把信号从处理函数带到普通线程，按
// /work → /ai 的顺序卸载，卸载失败再兜底 lazy umount。

static SIGNAL_FD: std::sync::atomic::AtomicI32 = std::sync::atomic::AtomicI32::new(-1);

extern "C" fn on_shutdown_signal(sig: libc::c_int) {
    let fd = SIGNAL_FD.load(std::sync::atomic::Ordering::Relaxed);
    if fd >= 0 {
        let b = [sig as u8];
        // async-signal-safe：只 write 一个字节；写端非阻塞，管道满也不阻塞
        unsafe {
            libc::write(fd, b.as_ptr() as *const libc::c_void, 1);
        }
    }
}

fn errno_of(e: &std::io::Error) -> i32 {
    e.raw_os_error().unwrap_or(0)
}

/// mountpoint 当前是否还挂着（读 /proc/self/mountinfo 第 5 列）
fn is_mounted(mp: &str) -> bool {
    let Ok(s) = std::fs::read_to_string("/proc/self/mountinfo") else {
        return false;
    };
    s.lines().any(|l| {
        l.split(" - ")
            .next()
            .and_then(|pre| pre.split_whitespace().nth(4))
            .map(|p| p == mp)
            .unwrap_or(false)
    })
}

fn lazy_umount(mp: &str) {
    match std::process::Command::new("/bin/umount").arg("-l").arg(mp).status() {
        Ok(s) if s.success() => eprintln!("ai-fused: lazy umount {mp} 成功"),
        Ok(s) => eprintln!("ai-fused: lazy umount {mp} 失败: exit={:?}", s.code()),
        Err(e) => eprintln!("ai-fused: lazy umount {mp} 失败: errno={} {e}", errno_of(&e)),
    }
}

/// 卸一个挂载点：先用 SessionUnmounter（会让 run() 循环退出），
/// 2 秒内没摘掉就兜底 `umount -l`，保证不把死挂载留给下一次启动。
fn unmount_one(name: &str, mp: &str, unmounter: &mut fuser::SessionUnmounter) {
    if let Err(e) = unmounter.unmount() {
        eprintln!("ai-fused: 卸载 {name} 失败: errno={} {e}", errno_of(&e));
    }
    for _ in 0..20 {
        if !is_mounted(mp) {
            eprintln!("ai-fused: 已卸载 {name} ({mp})");
            return;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    eprintln!("ai-fused: {name} 2s 内未摘除，改用 lazy umount ({mp})");
    lazy_umount(mp);
}

/// 装 SIGTERM/SIGINT/SIGHUP 处理：返回管道读端，写端存进静态变量。
fn install_shutdown_signals() -> std::io::Result<libc::c_int> {
    let mut fds = [0 as libc::c_int; 2];
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    let (rfd, wfd) = (fds[0], fds[1]);
    unsafe {
        let fl = libc::fcntl(wfd, libc::F_GETFL);
        if fl >= 0 {
            libc::fcntl(wfd, libc::F_SETFL, fl | libc::O_NONBLOCK);
        }
        libc::signal(libc::SIGTERM, on_shutdown_signal as libc::sighandler_t);
        libc::signal(libc::SIGINT, on_shutdown_signal as libc::sighandler_t);
        libc::signal(libc::SIGHUP, on_shutdown_signal as libc::sighandler_t);
    }
    SIGNAL_FD.store(wfd, std::sync::atomic::Ordering::Relaxed);
    Ok(rfd)
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mountpoint = args.get(1).cloned().unwrap_or_else(|| "/ai".to_string());
    if let Err(e) = std::fs::create_dir_all(&mountpoint) {
        eprintln!(
            "ai-fused: 无法创建挂载点 {mountpoint}: errno={} {e}",
            errno_of(&e)
        );
        std::process::exit(1);
    }

    // 信号管道必须在挂载之前就位：挂了再装会漏掉启动窗口里的 SIGTERM
    let shutdown_rfd = match install_shutdown_signals() {
        Ok(fd) => fd,
        Err(e) => {
            eprintln!("ai-fused: 安装信号处理失败: errno={} {e}", errno_of(&e));
            std::process::exit(1);
        }
    };

    let options = vec![
        MountOption::FSName("ai-fused".to_string()),
        MountOption::Subtype("ai".to_string()),
        MountOption::NoDev,
        MountOption::NoSuid,
        MountOption::DefaultPermissions,
    ];

    // 顺序固定：先 /ai，成功后再 /work。反过来 /work 的 janitor 会去读 /ai/tasks。
    eprintln!("ai-fused: mounting /ai/* at {mountpoint}");
    let work = workfs::new_shared(fsmeta::work_root());
    let fs = AiFs {
        last_reply: Mutex::new(None),
        files_reply: Mutex::new(None),
        work: work.clone(),
    };
    let mut ai_session = match fuser::Session::new(fs, &mountpoint, &options) {
        Ok(s) => s,
        Err(e) => {
            eprintln!(
                "ai-fused: 挂载 {mountpoint} 失败: errno={} {e}",
                errno_of(&e)
            );
            std::process::exit(1);
        }
    };
    eprintln!("ai-fused: mounted /ai at {mountpoint}");
    let mut ai_unmount_waiter = ai_session.unmount_callable();
    let mut ai_unmount_main = ai_session.unmount_callable();

    let (work_thread, mut work_unmount_waiter) = match workfs::mount_session(work.clone(), "/work") {
        Ok(v) => v,
        Err(e) => {
            // 回滚：/ai 已经挂上，不能留半挂载
            eprintln!(
                "ai-fused: 挂载 /work 失败: errno={} {e}；回滚卸载 {mountpoint}",
                errno_of(&e)
            );
            unmount_one("/ai", &mountpoint, &mut ai_unmount_main);
            std::process::exit(1);
        }
    };
    eprintln!("ai-fused: mounted /work");
    // 反扫盘：FUSE 遍历计数落盘（workspaced 每 5s 读差分）
    fuse_ops_writer();
    // 桌面 shell：进程内只读 HTTP（D15）
    ui_server();
    {
        let w = work.clone();
        std::thread::spawn(move || workfs::janitor(w, std::path::PathBuf::from("/ai/tasks")));
    }

    // 等待信号的线程：唯一负责「先 /work 后 /ai」的优雅卸载
    let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();
    let shutdown_seen = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    {
        let mp = mountpoint.clone();
        let seen = shutdown_seen.clone();
        std::thread::spawn(move || {
            let mut buf = [0u8; 1];
            loop {
                let n = unsafe {
                    libc::read(shutdown_rfd, buf.as_mut_ptr() as *mut libc::c_void, 1)
                };
                if n >= 0 {
                    break;
                }
                let e = std::io::Error::last_os_error();
                if e.kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                eprintln!("ai-fused: 信号管道读取失败: errno={} {e}", errno_of(&e));
                break;
            }
            seen.store(true, std::sync::atomic::Ordering::SeqCst);
            eprintln!(
                "ai-fused: 收到信号 {}，开始优雅卸载（顺序 /work → /ai）",
                buf[0] as i32
            );
            let t0 = std::time::Instant::now();
            unmount_one("/work", "/work", &mut work_unmount_waiter);
            unmount_one("/ai", &mp, &mut ai_unmount_waiter);
            eprintln!("ai-fused: 优雅卸载完成，用时 {:?}", t0.elapsed());
            let _ = done_tx.send(());
        });
    }

    let run_res = ai_session.run();
    // 信号路径要等卸载线程按 /work → /ai 顺序做完再走，避免日志与退出顺序错乱
    if shutdown_seen.load(std::sync::atomic::Ordering::SeqCst) {
        let _ = done_rx.recv_timeout(Duration::from_secs(5));
    }
    let ok = match &run_res {
        Ok(()) => true,
        Err(e) => {
            eprintln!("ai-fused: /ai 会话异常退出: errno={} {e}", errno_of(e));
            false
        }
    };
    // 兜底：正常路径上面已按顺序卸完，这里只处理异常退出
    let _ = work_thread.join();
    if is_mounted("/work") {
        eprintln!("ai-fused: 退出前 /work 仍在挂载，兜底卸载");
        lazy_umount("/work");
    }
    if is_mounted(&mountpoint) {
        eprintln!("ai-fused: 退出前 {mountpoint} 仍在挂载，兜底卸载");
        lazy_umount(&mountpoint);
    }
    eprintln!("ai-fused: 退出（exit={}）", if ok { 0 } else { 1 });
    std::process::exit(if ok { 0 } else { 1 });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn base_state(state: &str) -> serde_json::Value {
        serde_json::json!({
            "task_id": "t1", "label": "DEMO_ORDER", "state": state, "step": "0/3",
            "goal": "整理订单", "kind": "browser", "level": "L2",
            "scopes": ["/work/demo"], "created_at": 1000, "updated_at": 1005
        })
    }

    #[test]
    fn task_doc_waiting_approval_actions_and_no_token_leak() {
        let mut st = base_state("waiting");
        st["approval"] = serde_json::json!({
            "token": "SECRET_APPROVAL_TOKEN", "scopes": ["/work/demo"], "ttl_s": 300,
            "requested_at": 1000, "expires_at": 9_999_999_999i64, "approved_at": null
        });
        let doc = task_http_doc("t1", &st, 1010);
        let text = doc.to_string();
        assert!(!text.contains("SECRET_APPROVAL_TOKEN"), "approval token leaked: {text}");
        assert_eq!(doc["prompt"], "整理订单");
        assert_eq!(doc["goal"], "整理订单");
        assert_eq!(doc["approval"]["state"], "pending");
        assert_eq!(doc["has_handoff"], false);
        assert_eq!(doc["actions"], serde_json::json!(["approve", "takeover", "stop"]));
        assert_eq!(doc["elapsed_sec"], 10);
    }

    #[test]
    fn task_doc_expired_approval_has_no_approve_action() {
        let mut st = base_state("waiting");
        st["approval"] = serde_json::json!({
            "token": "SECRET_APPROVAL_TOKEN", "scopes": [], "ttl_s": 300,
            "requested_at": 1000, "expires_at": 1005, "approved_at": null
        });
        let doc = task_http_doc("t1", &st, 1010);
        assert_eq!(doc["approval"]["state"], "expired");
        assert_eq!(doc["actions"], serde_json::json!(["takeover", "stop"]));
    }

    #[test]
    fn task_doc_handoff_hides_token_and_offers_takeover() {
        let mut st = base_state("waiting");
        st["handoff_token"] = serde_json::json!("SECRET_HANDOFF_TOKEN");
        st["handoff"] = serde_json::json!({
            "tab_origin": "example.com", "reason": "captcha", "requested_at": 1000
        });
        let doc = task_http_doc("t1", &st, 1010);
        let text = doc.to_string();
        assert!(!text.contains("SECRET_HANDOFF_TOKEN"), "handoff token leaked: {text}");
        assert_eq!(doc["has_handoff"], true);
        assert_eq!(doc["tab_origin"], "example.com");
        assert_eq!(doc["handoff"]["reason"], "captcha");
        assert!(doc["handoff"].get("handoff_token").is_none());
        assert_eq!(doc["actions"], serde_json::json!(["takeover", "stop"]));
    }

    #[test]
    fn task_doc_action_table_matches_state_machine() {
        let expect = |state: &str, actions: serde_json::Value| {
            let doc = task_http_doc("t1", &base_state(state), 1010);
            assert_eq!(doc["actions"], actions, "state={state}");
        };
        expect("running", serde_json::json!(["pause", "takeover", "complete", "stop"]));
        expect("paused", serde_json::json!(["resume", "takeover", "complete", "stop"]));
        expect("manual", serde_json::json!(["handback", "complete", "stop"]));
        expect("done", serde_json::json!([]));
        expect("cancelled", serde_json::json!([]));
    }

    #[test]
    fn result_mime_is_safe() {
        assert_eq!(result_mime("a.html"), "text/plain; charset=utf-8");
        assert_eq!(result_mime("a.JSON"), "application/json; charset=utf-8");
        assert_eq!(result_mime("a.png"), "image/png");
        assert_eq!(result_mime("a.svg"), "image/svg+xml");
        assert_eq!(result_mime("a.bin"), "application/octet-stream");
        assert_eq!(result_mime("noext"), "application/octet-stream");
    }

    #[test]
    fn result_file_rejects_traversal() {
        assert!(ui_result_file("t1", "../secret").is_none());
        assert!(ui_result_file("t1", "a/b").is_none());
        assert!(ui_result_file("t1", ".hidden").is_none());
        assert!(ui_result_file("../etc", "passwd").is_none());
        assert!(ui_result_file("", "x").is_none());
    }

    fn valid_label(s: &str) -> bool {
        !s.is_empty()
            && s.len() <= 32
            && s.chars().all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_')
    }

    #[test]
    fn prompt_label_is_contract_safe() {
        // 旧实现直接拿提示词前 24 个字当 label，中文提示词会被 workspaced 的
        // ^[A-Z0-9_]{1,32}$ 校验拒绝（UI 的「跟 AI 说」因此永远建不了任务）
        let zh = task_label_from_prompt("整理本周订单");
        assert!(valid_label(&zh), "bad label: {zh}");
        assert!(zh.starts_with("AI_"));
        let same = task_label_from_prompt("整理本周订单");
        assert_eq!(zh, same);
        let en = task_label_from_prompt("check order #42");
        assert!(valid_label(&en), "bad label: {en}");
        assert_eq!(en, "CHECKORDER42");
        let long = task_label_from_prompt("a very long english prompt that goes beyond thirty two characters");
        assert!(valid_label(&long) && long.len() <= 32);
    }
}
