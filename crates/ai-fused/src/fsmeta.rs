//! /ai/fs/quota 与 system/info.disk 的数据来源（Phase 2 B 阶段）
//!
//! 后端是普通目录 /var/lib/ai-host/work（ext4 也能跑），不做 btrfs/CAS。

use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

pub fn work_root() -> PathBuf {
    PathBuf::from("/var/lib/ai-host/work")
}

pub fn scan_usage(p: &Path) -> (u64, u64) {
    let (mut bytes, mut inodes) = (0u64, 0u64);
    let mut stack = vec![p.to_path_buf()];
    while let Some(d) = stack.pop() {
        if let Ok(rd) = std::fs::read_dir(&d) {
            for e in rd.flatten() {
                inodes += 1;
                if let Ok(md) = e.metadata() {
                    if md.is_dir() {
                        stack.push(e.path());
                    } else {
                        bytes += md.len();
                    }
                }
            }
        }
    }
    (bytes, inodes)
}

/// 最近修改的任务目录（/ai/fs/quota 一次只报一个任务）
pub fn latest_task() -> String {
    let root = work_root();
    let mut task = String::from("t0");
    let mut best = 0u64;
    if let Ok(rd) = std::fs::read_dir(&root) {
        for e in rd.flatten() {
            let p = e.path();
            if !p.is_dir() {
                continue;
            }
            let ts = std::fs::metadata(&p)
                .and_then(|m| m.modified())
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_secs())
                .unwrap_or(0);
            if ts >= best {
                best = ts;
                task = e.file_name().to_string_lossy().to_string();
            }
        }
    }
    task
}

pub fn quota() -> serde_json::Value {
    let task = latest_task();
    let (bytes, inodes) = scan_usage(&work_root().join(&task));
    // 快照成本：索引守护维护 index.json（含每个快照的 exclusive_kb）
    let (snap_count, snap_kb) = snapshot_cost();
    serde_json::json!({
        "task_id": task,
        "used_mb": ((bytes as f64 / 1048576.0) * 10.0).round() / 10.0,
        "max_mb": 200,
        "inodes": inodes,
        "max_inodes": 2000,
        "quota_backend": "fuse",
        "snapshots_count": snap_count,
        "snapshots_exclusive_kb": snap_kb,
    })
}

/// /var/lib/ai-host/snapshots/index.json → (数量, 独占总量 KB)
fn snapshot_cost() -> (u64, u64) {
    let p = "/var/lib/ai-host/snapshots/index.json";
    let Ok(txt) = std::fs::read_to_string(p) else {
        return (0, 0);
    };
    let Ok(doc) = serde_json::from_str::<serde_json::Value>(&txt) else {
        return (0, 0);
    };
    let arr = doc.get("snapshots").and_then(|v| v.as_array());
    let Some(arr) = arr else { return (0, 0) };
    let mut kb = 0u64;
    for s in arr {
        kb += s.get("exclusive_kb").and_then(|v| v.as_u64()).unwrap_or(0);
    }
    (arr.len() as u64, kb)
}

fn statvfs_mb(p: &Path) -> (u64, u64) {
    use std::ffi::CString;
    let c = CString::new(p.to_string_lossy().to_string()).unwrap_or_default();
    unsafe {
        let mut st: libc::statvfs = std::mem::zeroed();
        if libc::statvfs(c.as_ptr(), &mut st) != 0 {
            return (0, 0);
        }
        let frsize = st.f_frsize as u64;
        (
            (st.f_blocks as u64 * frsize) / 1048576,
            (st.f_bavail as u64 * frsize) / 1048576,
        )
    }
}

/// 磁盘水位：avail<10% → readonly；avail<20% → stop；否则 ok
pub fn disk() -> serde_json::Value {
    let root = work_root();
    let (total_mb, avail_mb) = statvfs_mb(&root);
    let used_mb = total_mb.saturating_sub(avail_mb);
    let level = if avail_mb * 10 < total_mb {
        "readonly"
    } else if avail_mb * 5 < total_mb {
        "stop"
    } else {
        "ok"
    };
    let work_used = scan_usage(&root).0;
    serde_json::json!({
        "total_mb": total_mb,
        "used_mb": used_mb,
        "avail_mb": avail_mb,
        "level": level,
        "work_used_mb": ((work_used as f64 / 1048576.0) * 10.0).round() / 10.0,
        "work_pool_mb": 2048,
    })
}
