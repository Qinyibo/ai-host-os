//! /work 写入闸门（Phase 2 B 阶段）
//!
//! 四区模型里的"工作区"：唯一允许任务自由写的地方，但在 FUSE 层硬拦：
//!   - 顶层只允许 `<task_id>` 目录（t[0-9a-z_]{1,31}）
//!   - 任务目录下最多 3 层
//!   - 命名黑名单（.bak/.old/.orig/-copy/" copy"/(1)/备份/最终）→ EINVAL + "use /ai/fs/snapshot"
//!   - 每任务 200MB / 2000 inode → ENOSPC
//!   - TTL：任务 done/failed 后 10 分钟删除（5 分钟定时 + 手动触发文件）
//!
//! 后端是普通 ext4 目录（/var/lib/ai-host/work），不做 btrfs/CAS（留 Phase 3）。

use std::collections::HashMap;
use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use fuser::{
    FileAttr, FileType, Filesystem, MountOption, ReplyAttr, ReplyCreate, ReplyData, ReplyDirectory,
    ReplyEmpty, ReplyEntry, ReplyOpen, ReplyWrite, Request,
};

const TTL: Duration = Duration::from_secs(1);
const BLOCK: u32 = 512;
const MAX_DEPTH: usize = 3;
const MAX_BYTES: u64 = 200 * 1024 * 1024;
const MAX_INODES: u64 = 2000;

/// 配额默认 200MB / 2000 inode。仅为了压测索引规模（10 万文件）允许用环境变量
/// 临时放宽，默认行为与 FILE-MANAGEMENT §9 一致。
fn max_bytes() -> u64 {
    std::env::var("AI_WORK_MAX_BYTES")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(MAX_BYTES)
}

fn max_inodes() -> u64 {
    std::env::var("AI_WORK_MAX_INODES")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(MAX_INODES)
}
const TTL_SECS: u64 = 600;

fn now_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

#[derive(Default, Clone)]
pub struct TaskUsage {
    pub bytes: u64,
    pub inodes: u64,
}

pub struct WorkState {
    pub root: PathBuf,
    /// ino -> path
    pub inodes: HashMap<u64, PathBuf>,
    /// path -> ino
    pub rev: HashMap<PathBuf, u64>,
    pub next_ino: AtomicU64,
    pub usage: HashMap<String, TaskUsage>,
}

pub type Shared = Arc<Mutex<WorkState>>;

pub fn new_shared(root: PathBuf) -> Shared {
    let mut inodes = HashMap::new();
    let mut rev = HashMap::new();
    inodes.insert(1, root.clone());
    rev.insert(root.clone(), 1);
    let st = WorkState {
        root,
        inodes,
        rev,
        next_ino: AtomicU64::new(2),
        usage: HashMap::new(),
    };
    Arc::new(Mutex::new(st))
}

fn task_of(path: &Path, root: &Path) -> Option<String> {
    let rel = path.strip_prefix(root).ok()?;
    rel.components().next().map(|c| c.as_os_str().to_string_lossy().to_string())
}

fn depth_in_task(path: &Path, root: &Path) -> usize {
    let rel = match path.strip_prefix(root) {
        Ok(r) => r,
        Err(_) => return 0,
    };
    // 去掉 task 目录本身
    let n = rel.components().count();
    n.saturating_sub(1)
}

fn is_valid_task_name(name: &str) -> bool {
    let b = name.as_bytes();
    if b.is_empty() || b.len() > 32 {
        return false;
    }
    if b[0] != b't' {
        return false;
    }
    b[1..].iter().all(|c| c.is_ascii_digit() || c.is_ascii_lowercase() || *c == b'_')
}

fn bad_name(name: &str) -> bool {
    let n = name.to_lowercase();
    n.ends_with(".bak")
        || n.ends_with(".old")
        || n.ends_with(".orig")
        || n.ends_with("-copy")
        || n.contains(" copy")
        || n.contains("(1)")
        || n.contains("备份")
        || n.contains("最终")
        || n.contains('\u{0}')
}

/// FUSE 只能回 errno，带不了文字；把指引写进审计，AI 可读 /ai/audit/events.jsonl
fn audit_deny(path: &Path, reason: &str) {
    let line = format!(
        "{{\"ts\":{},\"actor\":\"ai-fused\",\"action\":\"work.deny\",\"path\":\"{}\",\"detail\":\"{}: use /ai/fs/snapshot\"}}\n",
        now_secs(),
        path.to_string_lossy().replace('"', "'"),
        reason
    );
    let p = Path::new("/var/lib/ai-host/audit/events.jsonl");
    if let Some(dir) = p.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    use std::io::Write;
    if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(p) {
        let _ = f.write_all(line.as_bytes());
    }
}

pub struct WorkFs {
    pub state: Shared,
}

impl WorkFs {
    fn path_of(&self, ino: u64) -> Option<PathBuf> {
        self.state.lock().ok()?.inodes.get(&ino).cloned()
    }

    fn ino_of(&self, path: &Path, create: bool) -> Option<u64> {
        let mut st = self.state.lock().ok()?;
        if let Some(i) = st.rev.get(path) {
            return Some(*i);
        }
        if !create {
            return None;
        }
        let ino = st.next_ino.fetch_add(1, Ordering::SeqCst);
        st.inodes.insert(ino, path.to_path_buf());
        st.rev.insert(path.to_path_buf(), ino);
        Some(ino)
    }

    fn attr_for(&self, path: &Path, ino: u64) -> Option<FileAttr> {
        let md = std::fs::symlink_metadata(path).ok()?;
        let kind = if md.is_dir() {
            FileType::Directory
        } else if md.file_type().is_symlink() {
            FileType::Symlink
        } else {
            FileType::RegularFile
        };
        use std::os::unix::fs::MetadataExt;
        Some(FileAttr {
            ino,
            size: md.len(),
            blocks: md.len().div_ceil(BLOCK as u64),
            atime: md.accessed().unwrap_or_else(|_| SystemTime::now()),
            mtime: md.modified().unwrap_or_else(|_| SystemTime::now()),
            ctime: SystemTime::now(),
            crtime: SystemTime::now(),
            kind,
            perm: if md.is_dir() { 0o755 } else { 0o644 },
            nlink: 1,
            uid: md.uid(),
            gid: md.gid(),
            rdev: 0,
            blksize: BLOCK,
            flags: 0,
        })
    }

    fn check_create(&self, parent: &Path, name: &str) -> Result<(), &'static str> {
        let st = self.state.lock().map_err(|_| "internal")?;
        let root = st.root.clone();
        drop(st);
        if bad_name(name) {
            return Err("EINVAL_BADNAME");
        }
        let target = parent.join(name);
        if parent == root {
            // 顶层只允许 task 目录
            return if is_valid_task_name(name) { Ok(()) } else { Err("EPERM_TOPLEVEL") };
        }
        if depth_in_task(&target, &root) > MAX_DEPTH {
            return Err("EINVAL_DEPTH");
        }
        Ok(())
    }

    fn quota_add(&self, task: &str, bytes_delta: i64, inode_delta: i64) -> bool {
        let mut st = match self.state.lock() {
            Ok(g) => g,
            Err(_) => return false,
        };
        let u = st.usage.entry(task.to_string()).or_default();
        let new_bytes = (u.bytes as i64 + bytes_delta).max(0) as u64;
        let new_inodes = (u.inodes as i64 + inode_delta).max(0) as u64;
        if new_bytes > max_bytes() || new_inodes > max_inodes() {
            return false;
        }
        u.bytes = new_bytes;
        u.inodes = new_inodes;
        true
    }

    /// scank 启动对账：遍历 work 根下的 task 目录，重建用量
    fn rescan(&self) {
        let mut st = match self.state.lock() {
            Ok(g) => g,
            Err(_) => return,
        };
        let root = st.root.clone();
        st.usage.clear();
        if let Ok(rd) = std::fs::read_dir(&root) {
            for e in rd.flatten() {
                let p = e.path();
                if !p.is_dir() {
                    continue;
                }
                let task = match p.file_name() {
                    Some(n) => n.to_string_lossy().to_string(),
                    None => continue,
                };
                let (mut bytes, mut inodes) = (0u64, 0u64);
                let mut stack = vec![p.clone()];
                while let Some(d) = stack.pop() {
                    if let Ok(sub) = std::fs::read_dir(&d) {
                        for f in sub.flatten() {
                            inodes += 1;
                            if let Ok(md) = f.metadata() {
                                if md.is_dir() {
                                    stack.push(f.path());
                                } else {
                                    bytes += md.len();
                                }
                            }
                        }
                    }
                }
                st.usage.insert(task, TaskUsage { bytes, inodes });
            }
        }
    }
}

fn reply_err(reply: ReplyEmpty, code: i32) {
    reply.error(code);
}

impl Filesystem for WorkFs {
    fn lookup(&mut self, _req: &Request<'_>, parent: u64, name: &OsStr, reply: ReplyEntry) {
        crate::bump_traversal();
        let Some(pp) = self.path_of(parent) else {
            return reply.error(libc::ENOENT);
        };
        let n = name.to_string_lossy().to_string();
        let target = pp.join(&n);
        let Some(ino) = self.ino_of(&target, true) else {
            return reply.error(libc::ENOENT);
        };
        if let Some(attr) = self.attr_for(&target, ino) {
            reply.entry(&TTL, &attr, 0);
        } else {
            // 不存在的路径从 inode 映射里清掉，避免脏缓存
            if let Ok(mut st) = self.state.lock() {
                st.inodes.remove(&ino);
                st.rev.remove(&target);
            }
            reply.error(libc::ENOENT);
        }
    }

    fn getattr(&mut self, _req: &Request<'_>, ino: u64, _fh: Option<u64>, reply: ReplyAttr) {
        crate::bump_traversal();
        let Some(p) = self.path_of(ino) else {
            return reply.error(libc::ENOENT);
        };
        match self.attr_for(&p, ino) {
            Some(a) => reply.attr(&TTL, &a),
            None => reply.error(libc::ENOENT),
        }
    }

    fn mkdir(
        &mut self,
        _req: &Request<'_>,
        parent: u64,
        name: &OsStr,
        _mode: u32,
        _umask: u32,
        reply: ReplyEntry,
    ) {
        let Some(pp) = self.path_of(parent) else {
            return reply.error(libc::ENOENT);
        };
        let n = name.to_string_lossy().to_string();
        match self.check_create(&pp, &n) {
            Ok(()) => {}
            Err("EINVAL_BADNAME") => {
                audit_deny(&pp.join(&n), "bad backup-like name");
                return reply.error(libc::EINVAL);
            }
            Err("EINVAL_DEPTH") => return reply.error(libc::EINVAL),
            Err("EPERM_TOPLEVEL") => return reply.error(libc::EPERM),
            Err(_) => return reply.error(libc::EIO),
        }
        let task = {
            let st = match self.state.lock() {
                Ok(g) => g,
                Err(_) => return reply.error(libc::EIO),
            };
            task_of(&pp.join(&n), &st.root)
        };
        if let Some(t) = &task {
            if !self.quota_add(t, 0, 1) {
                return reply.error(libc::ENOSPC);
            }
        }
        let target = pp.join(&n);
        if std::fs::create_dir(&target).is_err() {
            if let Some(t) = &task {
                self.quota_add(t, 0, -1);
            }
            return reply.error(libc::EIO);
        }
        let ino = self.ino_of(&target, true).unwrap_or(0);
        self.emit("mkdir", &target);
        match self.attr_for(&target, ino) {
            Some(a) => reply.entry(&TTL, &a, 0),
            None => reply.error(libc::EIO),
        }
    }

    fn create(
        &mut self,
        _req: &Request<'_>,
        parent: u64,
        name: &OsStr,
        _mode: u32,
        _umask: u32,
        _flags: i32,
        reply: ReplyCreate,
    ) {
        let Some(pp) = self.path_of(parent) else {
            return reply.error(libc::ENOENT);
        };
        let n = name.to_string_lossy().to_string();
        match self.check_create(&pp, &n) {
            Ok(()) => {}
            Err("EINVAL_BADNAME") => {
                audit_deny(&pp.join(&n), "bad backup-like name");
                return reply.error(libc::EINVAL);
            }
            Err("EINVAL_DEPTH") => return reply.error(libc::EINVAL),
            Err("EPERM_TOPLEVEL") => return reply.error(libc::EPERM),
            Err(_) => return reply.error(libc::EIO),
        }
        let target = pp.join(&n);
        let task = {
            let st = match self.state.lock() {
                Ok(g) => g,
                Err(_) => return reply.error(libc::EIO),
            };
            task_of(&target, &st.root)
        };
        if let Some(t) = &task {
            if !self.quota_add(t, 0, 1) {
                return reply.error(libc::ENOSPC);
            }
        }
        match std::fs::OpenOptions::new().create(true).write(true).truncate(true).open(&target) {
            Ok(_) => {
                let ino = self.ino_of(&target, true).unwrap_or(0);
                self.emit("create", &target);
                if let Some(a) = self.attr_for(&target, ino) {
                    reply.created(&TTL, &a, 0, 0, 0);
                } else {
                    reply.error(libc::EIO);
                }
            }
            Err(_) => {
                if let Some(t) = &task {
                    self.quota_add(t, 0, -1);
                }
                reply.error(libc::EIO);
            }
        }
    }

    fn open(&mut self, _req: &Request<'_>, ino: u64, _flags: i32, reply: ReplyOpen) {
        if self.path_of(ino).is_some() {
            reply.opened(0, 0);
        } else {
            reply.error(libc::ENOENT);
        }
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
        crate::bump_io();
        use std::io::{Read, Seek, SeekFrom};
        let Some(p) = self.path_of(ino) else {
            return reply.error(libc::ENOENT);
        };
        let mut f = match std::fs::File::open(&p) {
            Ok(f) => f,
            Err(_) => return reply.error(libc::ENOENT),
        };
        if f.seek(SeekFrom::Start(offset.max(0) as u64)).is_err() {
            return reply.error(libc::EIO);
        }
        let mut buf = vec![0u8; size as usize];
        match f.read(&mut buf) {
            Ok(n) => reply.data(&buf[..n]),
            Err(_) => reply.error(libc::EIO),
        }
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
        crate::bump_io();
        use std::io::{Seek, SeekFrom, Write};
        let Some(p) = self.path_of(ino) else {
            return reply.error(libc::ENOENT);
        };
        let old_len = std::fs::metadata(&p).map(|m| m.len()).unwrap_or(0);
        let task = {
            let st = match self.state.lock() {
                Ok(g) => g,
                Err(_) => return reply.error(libc::EIO),
            };
            task_of(&p, &st.root)
        };
        if let Some(t) = &task {
            let new_len = (offset.max(0) as u64).saturating_add(data.len() as u64);
            let delta = new_len.saturating_sub(old_len) as i64;
            if !self.quota_add(t, delta, 0) {
                return reply.error(libc::ENOSPC);
            }
        }
        let mut f = match std::fs::OpenOptions::new().write(true).open(&p) {
            Ok(f) => f,
            Err(_) => return reply.error(libc::EIO),
        };
        if f.seek(SeekFrom::Start(offset.max(0) as u64)).is_err() {
            return reply.error(libc::EIO);
        }
        match f.write(data) {
            Ok(n) => {
                self.emit("write", &p);
                reply.written(n as u32)
            }
            Err(_) => reply.error(libc::EIO),
        }
    }

    fn unlink(&mut self, _req: &Request<'_>, parent: u64, name: &OsStr, reply: ReplyEmpty) {
        let Some(pp) = self.path_of(parent) else {
            return reply.error(libc::ENOENT);
        };
        let target = pp.join(name);
        let size = std::fs::metadata(&target).map(|m| m.len()).unwrap_or(0);
        let task = {
            let st = match self.state.lock() {
                Ok(g) => g,
                Err(_) => return reply.error(libc::EIO),
            };
            task_of(&target, &st.root)
        };
        match std::fs::remove_file(&target) {
            Ok(_) => {
                if let Some(t) = &task {
                    self.quota_add(t, -(size as i64), -1);
                }
                if let Ok(mut st) = self.state.lock() {
                    if let Some(i) = st.rev.remove(&target) {
                        st.inodes.remove(&i);
                    }
                }
                self.emit("unlink", &target);
                reply.ok();
            }
            Err(_) => reply.error(libc::EIO),
        }
    }

    fn rmdir(&mut self, _req: &Request<'_>, parent: u64, name: &OsStr, reply: ReplyEmpty) {
        let Some(pp) = self.path_of(parent) else {
            return reply.error(libc::ENOENT);
        };
        let target = pp.join(name);
        match std::fs::remove_dir(&target) {
            Ok(_) => {
                if let Ok(mut st) = self.state.lock() {
                    if let Some(i) = st.rev.remove(&target) {
                        st.inodes.remove(&i);
                    }
                }
                self.emit("rmdir", &target);
                reply.ok();
            }
            Err(_) => reply.error(libc::EIO),
        }
    }

    fn rename(
        &mut self,
        _req: &Request<'_>,
        parent: u64,
        name: &OsStr,
        newparent: u64,
        newname: &OsStr,
        _flags: u32,
        reply: ReplyEmpty,
    ) {
        let (Some(pp), Some(np)) = (self.path_of(parent), self.path_of(newparent)) else {
            return reply.error(libc::ENOENT);
        };
        let newn = newname.to_string_lossy().to_string();
        if bad_name(&newn) {
            return reply.error(libc::EINVAL);
        }
        let src = pp.join(name);
        let dst = np.join(&newn);
        match std::fs::rename(&src, &dst) {
            Ok(_) => {
                if let Ok(mut st) = self.state.lock() {
                    if let Some(i) = st.rev.remove(&src) {
                        st.inodes.insert(i, dst.clone());
                        st.rev.insert(dst.clone(), i);
                    }
                }
                self.emit_rename(&src, &dst);
                reply.ok();
            }
            Err(_) => reply.error(libc::EIO),
        }
    }

    fn readdir(
        &mut self,
        _req: &Request<'_>,
        ino: u64,
        _fh: u64,
        offset: i64,
        mut reply: ReplyDirectory,
    ) {
        crate::bump_traversal();
        let Some(p) = self.path_of(ino) else {
            return reply.error(libc::ENOENT);
        };
        let mut entries: Vec<(u64, FileType, String)> = vec![
            (ino, FileType::Directory, ".".to_string()),
            (ino, FileType::Directory, "..".to_string()),
        ];
        if let Ok(rd) = std::fs::read_dir(&p) {
            for e in rd.flatten() {
                let path = e.path();
                let name = e.file_name().to_string_lossy().to_string();
                let kind = if path.is_dir() {
                    FileType::Directory
                } else {
                    FileType::RegularFile
                };
                let ci = self.ino_of(&path, true).unwrap_or(0);
                entries.push((ci, kind, name));
            }
        }
        for (i, (ci, kind, name)) in entries.into_iter().enumerate().skip(offset as usize) {
            if reply.add(ci, (i + 1) as i64, kind, name) {
                break;
            }
        }
        reply.ok();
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
        let Some(p) = self.path_of(ino) else {
            return reply.error(libc::ENOENT);
        };
        if let Some(sz) = size {
            if std::fs::OpenOptions::new().write(true).open(&p).and_then(|f| f.set_len(sz)).is_err() {
                return reply.error(libc::EIO);
            }
        }
        match self.attr_for(&p, ino) {
            Some(a) => reply.attr(&TTL, &a),
            None => reply.error(libc::ENOENT),
        }
    }
}

// ---------------------------------------------------------------- 索引写事件
//
// /work 的每一次 create/write/mkdir/unlink/rmdir/rename 都追加一行到 spool，
// 由 ai-workspaced 批量入库（200ms 或 512 条）。这里只做 O_APPEND 追加，
// 不做 fsync、不碰 SQLite —— FUSE 线程里绝不允许被索引拖慢。

pub fn index_spool_dir() -> PathBuf {
    PathBuf::from("/var/lib/ai-host/index/spool")
}

/// backend 绝对路径 → 逻辑路径（/work/<task>/...）
fn logical_path(path: &Path, root: &Path) -> String {
    let rel = path.strip_prefix(root).unwrap_or(path);
    format!("/work/{}", rel.to_string_lossy())
}

fn task_of_logical(logical: &str) -> Option<String> {
    let rest = logical.strip_prefix("/work/")?;
    let t = rest.split('/').next().unwrap_or("");
    if t.is_empty() {
        None
    } else {
        Some(t.to_string())
    }
}

fn spool_line(op: &str, logical: &str, backend: &Path, from: Option<&str>) {
    use std::os::unix::fs::MetadataExt;
    // 注意：stat 必须打 backend（ext4），绝不能 stat 逻辑路径 —— 那会再次进入
    // 本 FUSE 会话，单线程 dispatch 下直接死锁（实测 dd 卡在 D 状态）。
    let md = std::fs::symlink_metadata(backend).ok();
    let (size, inode, mtime, kind) = match &md {
        Some(m) => {
            let mtime = m
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_secs())
                .unwrap_or(0);
            (m.len(), m.ino(), mtime, if m.is_dir() { "dir" } else { "file" })
        }
        None => (0, 0, now_secs() as u64, "file"),
    };
    let mut doc = serde_json::json!({
        "op": op,
        "path": logical,
        "inode": inode,
        "size": size,
        "mtime": mtime,
        "kind": kind,
        "task_id": task_of_logical(logical),
        "ts": now_secs(),
    });
    if let Some(f) = from {
        doc["from"] = serde_json::Value::String(f.to_string());
    }
    let dir = index_spool_dir();
    let _ = std::fs::create_dir_all(&dir);
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(dir.join("events.jsonl"))
    {
        use std::io::Write as _;
        let _ = writeln!(f, "{}", doc);
    }
    // 唤醒索引器（socket activation）：没人连时 ai-workspaced 不常驻，0 内存
    crate::wake_workspaced();
}

impl WorkFs {
    /// 事件里只写逻辑路径；backend 路径单独传给 stat（绝不 stat 逻辑路径）
    fn emit(&self, op: &str, backend: &Path) {
        let root = match self.state.lock() {
            Ok(g) => g.root.clone(),
            Err(_) => return,
        };
        let logical = logical_path(backend, &root);
        spool_line(op, &logical, backend, None);
    }

    fn emit_rename(&self, from: &Path, to: &Path) {
        let root = match self.state.lock() {
            Ok(g) => g.root.clone(),
            Err(_) => return,
        };
        let dst = logical_path(to, &root);
        let src = logical_path(from, &root);
        spool_line("rename", &dst, to, Some(&src));
    }
}

/// TTL janitor：每 5 分钟扫一次；任务状态 done/failed 且目录 10 分钟没动 → 删除
pub fn janitor(shared: Shared, ai_tasks: PathBuf) {
    loop {
        std::thread::sleep(Duration::from_secs(300));
        run_janitor(&shared, &ai_tasks);
    }
}

pub fn run_janitor(shared: &Shared, ai_tasks: &Path) {
    let st = match shared.lock() {
        Ok(g) => g,
        Err(_) => return,
    };
    let root = st.root.clone();
    drop(st);
    let Ok(rd) = std::fs::read_dir(&root) else { return };
    for e in rd.flatten() {
        let p = e.path();
        if !p.is_dir() {
            continue;
        }
        let task = e.file_name().to_string_lossy().to_string();
        let status = std::fs::read_to_string(ai_tasks.join(&task).join("status"))
            .ok()
            .and_then(|t| serde_json::from_str::<serde_json::Value>(&t).ok())
            .and_then(|v| v.get("state").and_then(|s| s.as_str()).map(|s| s.to_string()));
        let finished = matches!(status.as_deref(), Some("done") | Some("failed"));
        if !finished {
            continue;
        }
        let age = std::fs::metadata(&p)
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| t.elapsed().ok())
            .map(|d| d.as_secs())
            .unwrap_or(0);
        if age >= TTL_SECS {
            let _ = std::fs::remove_dir_all(&p);
            if let Ok(mut g) = shared.lock() {
                g.usage.remove(&task);
                g.rev.retain(|k, _| !k.starts_with(&p));
                let keep: Vec<u64> = g.inodes.iter().filter(|(_, v)| v.starts_with(&p)).map(|(k, _)| *k).collect();
                for k in keep {
                    g.inodes.remove(&k);
                }
            }
        }
    }
}

/// 挂载 /work 并返回 (会话线程, 卸载句柄)。
///
/// 与 `fuser::mount2` 的区别：这里把 `SessionUnmounter` 交出去，调用方可以在收到
/// SIGTERM 时先卸 /work 再卸 /ai，而不是带着两个死挂载直接退进程。
pub fn mount_session(
    shared: Shared,
    mountpoint: &str,
) -> std::io::Result<(std::thread::JoinHandle<std::io::Result<()>>, fuser::SessionUnmounter)> {
    std::fs::create_dir_all(mountpoint)?;
    // AllowOther 是必须的：/work 由 root 挂载，而桌面（pcmanfm）以 ai-shell 运行。
    // 不加这一项时，非 root 进程对 /work 一律 EACCES —— 用户视角走查里
    // pcmanfm 输 /work 弹出 "The specified directory '/work' is not valid" 就是这个。
    let options = vec![
        MountOption::FSName("ai-work".to_string()),
        MountOption::Subtype("work".to_string()),
        MountOption::NoDev,
        MountOption::NoSuid,
        MountOption::DefaultPermissions,
        MountOption::AllowOther,
    ];
    let mut session = fuser::Session::new(WorkFs { state: shared }, mountpoint, &options)?;
    let unmounter = session.unmount_callable();
    let handle = std::thread::spawn(move || session.run());
    Ok((handle, unmounter))
}

/// 阻塞式挂载（脚本/单测用）：等价于 mount_session + join。
pub fn mount(shared: Shared, mountpoint: &str) -> std::io::Result<()> {
    let (handle, _unmounter) = mount_session(shared, mountpoint)?;
    match handle.join() {
        Ok(r) => r,
        Err(_) => Err(std::io::Error::new(
            std::io::ErrorKind::Other,
            "/work FUSE 会话线程 panic",
        )),
    }
}
