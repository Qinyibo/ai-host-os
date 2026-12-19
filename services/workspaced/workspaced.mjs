#!/usr/bin/env node
// ai-workspaced —— 文件元数据索引守护（Phase 2 B2）
//
// 职责（FILE-MANAGEMENT §12）：
//   1. 把 ai-fused 追加的 /work 写事件（create/write/mkdir/unlink/rmdir/rename）
//      批量入库：SQLite WAL，200ms 或 512 条提交一次，绝不每条 fsync。
//   2. 回答 /ai/files/query：从 index/queue/*.json 取 DSL，结果写 replies/*.json。
//   3. 每 5s 落盘 /ai/files/index（最近 200 条 JSONL）与 /ai/files/stats。
//   4. 启动时若库是空的，只扫 /var/lib/ai-host/work 做一次 bootstrap（永不整盘 walk）。
//
// 明确不做：find/du 能力、整盘扫描、每条事件的 fsync。

import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import crypto from 'node:crypto';
import zlib from 'node:zlib';
import { spawnSync } from 'node:child_process';
import { DatabaseSync } from 'node:sqlite';

const INDEX_DIR = process.env.AI_INDEX_DIR || '/var/lib/ai-host/index';
const WORK_ROOT = process.env.AI_WORK_ROOT || '/var/lib/ai-host/work';
const SPOOL = path.join(INDEX_DIR, 'spool', 'events.jsonl');
const DB_PATH = process.env.AI_INDEX_DB || path.join(INDEX_DIR, 'files.db');
const QUEUE = path.join(INDEX_DIR, 'queue');
const REPLIES = path.join(INDEX_DIR, 'replies');
const OFFSET_FILE = path.join(INDEX_DIR, 'spool.offset');
const RECENT_FILE = path.join(INDEX_DIR, 'recent.jsonl');
const STATS_FILE = path.join(INDEX_DIR, 'stats.json');
const AUDIT_FILE = '/var/lib/ai-host/audit/events.jsonl';

const BATCH_MAX = 512;
const TICK_MS = 200;
const STATS_MS = 5000;
const QUEUE_MS = 10;
const MAX_BROWSE = 50000;

// ---- 反扫盘三层（FILE-MANAGEMENT §12.4）----
// 能力层：dsh 插件只给 fs_search(query)（不在本进程）；
// 限流层：本进程把 ai-core.slice 的 io.max 降到 50MB/s；
// 检测层：每 5s 采 io.stat + FUSE 遍历计数，10s 窗口超限即写审计。
const CORE_CGROUP = process.env.AI_CORE_CGROUP || '/sys/fs/cgroup/ai.slice/ai-core.slice';
const IO_STAT = path.join(CORE_CGROUP, 'io.stat');
const IO_MAX = path.join(CORE_CGROUP, 'io.max');
const FUSE_OPS = path.join(INDEX_DIR, 'fuse-ops.json');
const DETECT_MS = 5000;
const WINDOW_MS = 10000;
const WALK_BYTES_LIMIT = 500 * 1024 * 1024;   // 10s 读 >500MB
const WALK_OPS_LIMIT = 50000;                 // 10s inode 遍历 >5 万次
const THROTTLE_BPS = 50 * 1024 * 1024;        // 触发后 50MB/s
const THROTTLE_SECS = Number(process.env.AI_THROTTLE_SECS || 60);  // 限流保持时间

let throttleTimer = null;

function restoreThrottle(dev) {
  try {
    fs.writeFileSync(IO_MAX, `${dev} rbps=max wbps=max\n`);
    audit({ ts: Math.floor(Date.now() / 1000), event: 'io_max_restored', device: dev });
    log('io.max 已恢复（max）');
  } catch (e) {
    audit({ ts: Math.floor(Date.now() / 1000), event: 'io_max_restore_failed', error: String(e.message || e) });
  }
}

for (const d of [INDEX_DIR, path.dirname(SPOOL), QUEUE, REPLIES]) {
  fs.mkdirSync(d, { recursive: true });
}

function log(...a) {
  console.log(`[workspaced]`, ...a);
}

const db = new DatabaseSync(DB_PATH);
db.exec(`
PRAGMA journal_mode=WAL;
PRAGMA synchronous=NORMAL;
PRAGMA busy_timeout=5000;
-- 4GB 机：页缓存固定 1MB（默认 2MB）；索引始终热在 page cache，不靠 SQLite 自己囤
PRAGMA cache_size=-1000;
PRAGMA mmap_size=0;
CREATE TABLE IF NOT EXISTS files(
  path TEXT PRIMARY KEY,
  inode INTEGER DEFAULT 0,
  size INTEGER DEFAULT 0,
  mtime INTEGER DEFAULT 0,
  ctime INTEGER DEFAULT 0,
  kind TEXT DEFAULT 'file',
  mime TEXT,
  sha256 TEXT,
  task_id TEXT,
  tags TEXT DEFAULT '[]',
  refcount INTEGER DEFAULT 1,
  updated INTEGER DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_files_mtime ON files(mtime);
CREATE INDEX IF NOT EXISTS idx_files_size ON files(size);
CREATE INDEX IF NOT EXISTS idx_files_task ON files(task_id);
CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT);
`);

const upsert = db.prepare(`
INSERT INTO files(path,inode,size,mtime,ctime,kind,mime,task_id,tags,refcount,updated)
VALUES(?,?,?,?,?,?,?,?,?,?,?)
ON CONFLICT(path) DO UPDATE SET
  inode=excluded.inode, size=excluded.size, mtime=excluded.mtime,
  ctime=excluded.ctime, kind=excluded.kind, mime=excluded.mime,
  task_id=excluded.task_id, updated=excluded.updated
`);
const delOne = db.prepare('DELETE FROM files WHERE path=?');
const delTree = db.prepare("DELETE FROM files WHERE path=? OR path LIKE ? ESCAPE '\\'");
const count = db.prepare('SELECT COUNT(*) AS n FROM files');
const upsertMeta = db.prepare('INSERT INTO meta(k,v) VALUES(?,?) ON CONFLICT(k) DO UPDATE SET v=excluded.v');
const getMeta = db.prepare('SELECT v FROM meta WHERE k=?');

const MIME = {
  '.md': 'text/markdown', '.txt': 'text/plain', '.json': 'application/json',
  '.jsonl': 'application/x-jsonlines', '.csv': 'text/csv', '.log': 'text/plain',
  '.html': 'text/html', '.css': 'text/css', '.js': 'text/javascript',
  '.mjs': 'text/javascript', '.png': 'image/png', '.jpg': 'image/jpeg',
  '.jpeg': 'image/jpeg', '.gif': 'image/gif', '.svg': 'image/svg+xml',
  '.pdf': 'application/pdf', '.zip': 'application/zip', '.tar': 'application/x-tar',
  '.gz': 'application/gzip', '.yaml': 'application/yaml', '.yml': 'application/yaml',
  '.sh': 'text/x-shellscript', '.py': 'text/x-python',
};

function mimeOf(p) {
  return MIME[path.extname(p).toLowerCase()] || 'application/octet-stream';
}

function taskOf(logical) {
  const m = /^\/work\/([^/]+)\//.exec(logical);
  return m ? m[1] : null;
}

function backendOf(logical) {
  if (logical === '/work' || logical === '/work/') return WORK_ROOT;
  if (!logical.startsWith('/work/')) return null;
  return path.join(WORK_ROOT, logical.slice('/work/'.length));
}

function escapeLike(s) {
  return s.replace(/[\\%_]/g, (c) => '\\' + c);
}

function audit(obj) {
  try {
    fs.mkdirSync(path.dirname(AUDIT_FILE), { recursive: true });
    fs.appendFileSync(AUDIT_FILE, JSON.stringify(obj) + '\n');
  } catch { /* 审计失败不能拖垮索引 */ }
}

// ---------------------------------------------------------------- 反扫盘检测

let ioWindow = [];
let lastWalkAudit = 0;

function ioStatSnapshot() {
  try {
    const txt = fs.readFileSync(IO_STAT, 'utf8');
    let rbytes = 0, rios = 0;
    const devs = [];
    for (const line of txt.split('\n')) {
      const t = line.trim();
      if (!t) continue;
      const [dev, ...pairs] = t.split(/\s+/);
      if (!/^\d+:\d+$/.test(dev || '')) continue;
      devs.push(dev);
      for (const kv of pairs) {
        const [k, v] = kv.split('=');
        if (k === 'rbytes') rbytes += Number(v) || 0;
        if (k === 'rios') rios += Number(v) || 0;
      }
    }
    return { rbytes, rios, devs };
  } catch {
    return null;
  }
}

function fuseTraversal() {
  try {
    return Number(JSON.parse(fs.readFileSync(FUSE_OPS, 'utf8')).traversal) || 0;
  } catch {
    return 0;
  }
}

function applyThrottle(dev) {
  if (!dev) return false;
  try {
    fs.writeFileSync(IO_MAX, `${dev} rbps=${THROTTLE_BPS} wbps=${THROTTLE_BPS}\n`);
    if (throttleTimer) clearTimeout(throttleTimer);
    // 限流是刹车，不是永久罚站：THROTTLE_SECS 后自动恢复，并写审计
    throttleTimer = setTimeout(() => restoreThrottle(dev), THROTTLE_SECS * 1000);
    return true;
  } catch (e) {
    audit({ ts: Math.floor(Date.now() / 1000), event: 'io_max_failed', error: String(e.message || e) });
    return false;
  }
}

function detectWalk() {
  const io = ioStatSnapshot();
  const trav = fuseTraversal();
  const now = Date.now();
  if (io) ioWindow.push({ ts: now, rbytes: io.rbytes, rios: io.rios, traversal: trav, devs: io.devs });
  ioWindow = ioWindow.filter((s) => now - s.ts <= WINDOW_MS + 2000);
  if (ioWindow.length < 2) return;
  const first = ioWindow[0];
  const span = now - first.ts;
  if (span < 8000) return;
  const dBytes = (io ? io.rbytes : first.rbytes) - first.rbytes;
  const dRios = (io ? io.rios : first.rios) - first.rios;
  const dTraversal = trav - first.traversal;
  const byteHit = dBytes > WALK_BYTES_LIMIT;
  const opHit = dTraversal > WALK_OPS_LIMIT || dRios > WALK_OPS_LIMIT;
  if (!byteHit && !opHit) return;
  if (now - lastWalkAudit < 30000) return;     // 同一次扫盘不刷屏
  lastWalkAudit = now;
  const basis = [];
  if (byteHit) basis.push('read_bytes');
  if (dTraversal > WALK_OPS_LIMIT) basis.push('fuse_traversal');
  if (dRios > WALK_OPS_LIMIT) basis.push('read_iops');
  const throttled = applyThrottle((io && io.devs && io.devs[0]) || (first.devs && first.devs[0]));
  audit({
    ts: Math.floor(now / 1000),
    event: 'walk_detected',
    basis,
    window_s: Math.round(span / 1000),
    read_bytes: dBytes,
    read_ios: dRios,
    fuse_traversal_ops: dTraversal,
    cgroup: CORE_CGROUP,
    io_max_applied: throttled,
    io_max_bps: throttled ? THROTTLE_BPS : null,
  });
  if (throttled) log(`walk_detected（${basis.join('+')}），io.max 已降到 50MB/s`);
}

// ---------------------------------------------------------------- 夜间增量对账
//
// 只比 mtime 变化子树：目录 mtime 与索引一致 → 整棵子树直接跳过，绝不整盘 walk。
// 单次预算默认 30s，超时即退出并写审计（下次继续，可续跑）。

function reconcile() {
  const budget = Number(process.env.AI_RECONCILE_BUDGET_MS || 30000);
  const t0 = Date.now();
  let scanned = 0, skipped = 0, fixed = 0, removed = 0, missingDirs = 0, timedOut = false;
  // 只遍历「索引里的目录」（不是文件）：每个目录 stat 一次，mtime 没变就跳过整棵子树。
  // 这样每次对账的成本 ≈ 目录数，与文件数无关，绝不整盘 walk。
  const dirs = db.prepare("SELECT path FROM files WHERE kind='dir' ORDER BY path").all();
  const pick = db.prepare('SELECT size,mtime,kind FROM files WHERE path=?');
  const dirChildren = db.prepare("SELECT path FROM files WHERE path LIKE ? ESCAPE '\\'");
  const updDirMtime = db.prepare('UPDATE files SET mtime=? WHERE path=?');
  for (const { path: d } of dirs) {
    if (Date.now() - t0 > budget) { timedOut = true; break; }
    const backend = backendOf(d);
    let st;
    try { st = fs.statSync(backend); } catch {
      delTree.run(d, escapeLike(d) + '/%');
      missingDirs++; removed++;
      continue;
    }
    const prevDir = pick.get(d);
    const mt = Math.floor(st.mtimeMs / 1000);
    if (prevDir && Math.abs(Number(prevDir.mtime) - mt) <= 1) { skipped++; continue; }
    let entries = [];
    try { entries = fs.readdirSync(backend, { withFileTypes: true }); } catch { continue; }
    scanned++;
    const seen = new Set();
    for (const e of entries) {
      const abs = path.join(backend, e.name);
      const logical = d === '/work' ? `/work/${e.name}` : `${d}/${e.name}`;
      seen.add(logical);
      let lst;
      try { lst = fs.lstatSync(abs); } catch { continue; }
      const kind = lst.isDirectory() ? 'dir' : (lst.isSymbolicLink() ? 'symlink' : 'file');
      const emt = Math.floor(lst.mtimeMs / 1000);
      const prev = pick.get(logical);
      if (!prev || Number(prev.size) !== lst.size || Number(prev.mtime) !== emt || prev.kind !== kind) {
        upsert.run(logical, Number(lst.ino), lst.isDirectory() ? 0 : lst.size, emt, emt,
          kind, mimeOf(logical), taskOf(logical), '[]', 1, Date.now() / 1000);
        fixed++;
      }
    }
    // 只清理这一层消失的子项（更深层由子目录自己的 mtime 变化负责）
    for (const r of dirChildren.all(escapeLike(d) + '/%')) {
      const rel = r.path.slice(d.length + 1);
      if (!rel.includes('/') && !seen.has(r.path)) { delOne.run(r.path); removed++; }
    }
    updDirMtime.run(mt, d);
  }
  const duration = Date.now() - t0;
  if (!timedOut) upsertMeta.run('last_reconcile_at', String(Math.floor(Date.now() / 1000)));
  const result = {
    ts: Math.floor(Date.now() / 1000),
    event: 'reconcile_done',
    scanned_dirs: scanned,
    skipped_subtrees: skipped,
    fixed_rows: fixed,
    removed_rows: removed,
    missing_dirs: missingDirs,
    duration_ms: duration,
    budget_ms: budget,
    timed_out: timedOut,
  };
  audit(result);
  log(`对账完成：读 ${scanned} 目录 / 跳过 ${skipped} / 修正 ${fixed} / 删除 ${removed} / ${duration}ms timed_out=${timedOut}`);
  return timedOut ? 2 : 0;
}

// ---------------------------------------------------------------- spool 导入

function readOffset() {
  try {
    const n = Number(fs.readFileSync(OFFSET_FILE, 'utf8').trim());
    return Number.isFinite(n) && n >= 0 ? n : 0;
  } catch {
    return 0;
  }
}

let offset = readOffset();
let imported = 0;

function applyEvents(evs) {
  const t0 = Date.now();
  let lastTs = 0;
  db.exec('BEGIN');
  try {
    for (const ev of evs) {
      const p = ev.path;
      if (!p) continue;
      const op = ev.op;
      const task = ev.task_id || taskOf(p) || null;
      const mtime = Number(ev.mtime) || Math.floor(Date.now() / 1000);
      lastTs = Math.max(lastTs, Number(ev.ts) || 0);
      if (op === 'unlink') {
        delOne.run(p);
      } else if (op === 'rmdir') {
        delTree.run(p, escapeLike(p) + '/%');
      } else if (op === 'rename') {
        const from = ev.from;
        if (from) delTree.run(from, escapeLike(from) + '/%');
        upsert.run(p, Number(ev.inode) || 0, Number(ev.size) || 0, mtime, mtime,
          ev.kind === 'dir' ? 'dir' : 'file', mimeOf(p), task, '[]', 1, Date.now() / 1000);
      } else {
        // create / write / mkdir
        const st = (() => {
          try { return fs.lstatSync(backendOf(p) || p); } catch { return null; }
        })();
        const inode = Number(ev.inode) || (st ? Number(st.ino) : 0);
        const size = st ? st.size : Number(ev.size) || 0;
        const kind = (ev.kind === 'dir' || (st && st.isDirectory())) ? 'dir' : 'file';
        const mt = Math.floor((st ? st.mtimeMs : Date.now()) / 1000);
        upsert.run(p, inode, size, mt, mt, kind, mimeOf(p), task, '[]', 1, Date.now() / 1000);
      }
    }
    if (lastTs) upsertMeta.run('last_event_ts', String(lastTs));
    upsertMeta.run('last_import_at', String(Math.floor(Date.now() / 1000)));
    db.exec('COMMIT');
  } catch (e) {
    try { db.exec('ROLLBACK'); } catch {}
    log('batch 失败', e.message);
    return 0;
  }
  imported += evs.length;
  return Date.now() - t0;
}

function importOnce() {
  let st;
  try { st = fs.statSync(SPOOL); } catch { return 0; }
  if (st.size < offset) offset = 0;           // spool 被截断 → 从头来
  if (st.size === offset) return 0;
  const len = Math.min(st.size - offset, 4 * 1024 * 1024);
  const buf = Buffer.alloc(len);
  const fd = fs.openSync(SPOOL, 'r');
  try { fs.readSync(fd, buf, 0, len, offset); } finally { fs.closeSync(fd); }
  const lastNl = buf.lastIndexOf(10);
  if (lastNl < 0) return 0;
  const text = buf.subarray(0, lastNl + 1).toString('utf8');
  const evs = [];
  for (const line of text.split('\n')) {
    if (!line.trim()) continue;
    try { evs.push(JSON.parse(line)); } catch { /* 坏行跳过，不阻塞后续 */ }
  }
  if (evs.length) {
    const ms = applyEvents(evs);
    if (ms > 50) log(`导入 ${evs.length} 条耗时 ${ms}ms`);
  }
  offset += lastNl + 1;
  try { fs.writeFileSync(OFFSET_FILE, String(offset)); } catch {}
  return evs.length;
}

// ---------------------------------------------------------------- bootstrap

function bootstrap() {
  const n = count.get().n;
  if (n > 0) return;
  if (!fs.existsSync(WORK_ROOT)) return;
  const t0 = Date.now();
  let seen = 0;
  const stack = [{ dir: WORK_ROOT, depth: 0 }];
  db.exec('BEGIN');
  try {
    while (stack.length && seen < MAX_BROWSE) {
      const { dir, depth } = stack.pop();
      let rd;
      try { rd = fs.readdirSync(dir, { withFileTypes: true }); } catch { continue; }
      for (const e of rd) {
        const abs = path.join(dir, e.name);
        const logical = '/work' + abs.slice(WORK_ROOT.length);
        let st;
        try { st = fs.lstatSync(abs); } catch { continue; }
        const kind = st.isDirectory() ? 'dir' : (st.isSymbolicLink() ? 'symlink' : 'file');
        const mt = Math.floor(st.mtimeMs / 1000);
        upsert.run(logical, Number(st.ino), st.isDirectory() ? 0 : st.size, mt, mt,
          kind, mimeOf(logical), taskOf(logical), '[]', 1, Date.now() / 1000);
        seen++;
        if (kind === 'dir' && depth < 6) stack.push({ dir: abs, depth: depth + 1 });
        if (seen >= MAX_BROWSE) break;
      }
    }
    db.exec('COMMIT');
  } catch (e) {
    try { db.exec('ROLLBACK'); } catch {}
    log('bootstrap 失败', e.message);
    return;
  }
  upsertMeta.run('bootstrap_at', String(Math.floor(Date.now() / 1000)));
  log(`bootstrap 完成：${seen} 条，${Date.now() - t0}ms`);
}

// ---------------------------------------------------------------- 查询

function globToLike(g) {
  let out = '';
  for (const ch of g) {
    if (ch === '*') out += '%';
    else if (ch === '?') out += '_';
    else if (ch === '%' || ch === '_' || ch === '\\') out += '\\' + ch;
    else out += ch;
  }
  return out;
}

function b64enc(o) { return Buffer.from(JSON.stringify(o)).toString('base64url'); }
function b64dec(s) {
  try { return JSON.parse(Buffer.from(s, 'base64url').toString('utf8')); } catch { return null; }
}

const ORDER = {
  'mtime:desc': { sql: 'mtime DESC, path ASC', cur: (c) => ['(mtime < ? OR (mtime = ? AND path > ?))', [c.v, c.v, c.p]] },
  'mtime:asc': { sql: 'mtime ASC, path ASC', cur: (c) => ['(mtime > ? OR (mtime = ? AND path > ?))', [c.v, c.v, c.p]] },
  'size:desc': { sql: 'size DESC, path ASC', cur: (c) => ['(size < ? OR (size = ? AND path > ?))', [c.v, c.v, c.p]] },
  'path:asc': { sql: 'path ASC', cur: (c) => ['path > ?', [c.p]] },
};

function runQuery(q) {
  const t0 = process.hrtime.bigint();
  const prefix = String(q.path_prefix || '');
  if (prefix.length < 2 || prefix.length > 512) {
    return { error: 'EINVAL: path_prefix 必填（2..512 字符），禁止全库扫' };
  }
  const limit = Math.min(Math.max(Number(q.limit) || 50, 1), 200);
  const orderKey = ORDER[q.order] ? q.order : 'mtime:desc';
  const order = ORDER[orderKey];
  const where = ["path LIKE ? ESCAPE '\\'"];
  const args = [escapeLike(prefix) + '%'];
  if (q.name_glob) { where.push("path LIKE ? ESCAPE '\\'"); args.push('%' + globToLike(String(q.name_glob))); }
  if (q.min_size != null) { where.push('size >= ?'); args.push(Number(q.min_size)); }
  if (q.max_size != null) { where.push('size <= ?'); args.push(Number(q.max_size)); }
  if (q.kind) { where.push('kind = ?'); args.push(String(q.kind)); }
  if (q.task_id) { where.push('task_id = ?'); args.push(String(q.task_id)); }
  if (q.tag) { where.push("tags LIKE ? ESCAPE '\\'"); args.push('%"' + escapeLike(String(q.tag)) + '"%'); }
  let cursor = null;
  if (q.cursor) {
    cursor = b64dec(String(q.cursor));
    if (cursor && typeof cursor.p === 'string') {
      const [cond, cargs] = order.cur(cursor);
      where.push(cond);
      args.push(...cargs);
    }
  }
  const sql = `SELECT path,inode,size,mtime,ctime,kind,mime,sha256,task_id,tags,refcount
               FROM files WHERE ${where.join(' AND ')}
               ORDER BY ${order.sql} LIMIT ${limit + 1}`;
  let rows;
  try {
    rows = db.prepare(sql).all(...args);
  } catch (e) {
    return { error: 'EINVAL: ' + e.message };
  }
  const hasMore = rows.length > limit;
  const page = hasMore ? rows.slice(0, limit) : rows;
  const items = page.map((r) => {
    const o = { path: r.path, size: r.size, mtime: r.mtime, ctime: r.ctime, kind: r.kind };
    if (r.inode) o.inode = r.inode;
    if (r.mime) o.mime = r.mime;
    if (r.sha256) o.sha256 = r.sha256;
    if (r.task_id) o.task_id = r.task_id;
    let tags = [];
    try { tags = JSON.parse(r.tags || '[]'); } catch {}
    if (Array.isArray(tags) && tags.length) o.tags = tags.slice(0, 8);
    if (r.refcount != null) o.refcount = r.refcount;
    return o;
  });
  let nextCursor;
  if (hasMore && page.length) {
    const last = page[page.length - 1];
    const v = orderKey.startsWith('mtime') ? last.mtime : orderKey.startsWith('size') ? last.size : last.path;
    nextCursor = b64enc({ v, p: last.path });
  }
  const out = {
    items,
    returned: items.length,
    has_more: hasMore,
    took_ms: Number(process.hrtime.bigint() - t0) / 1e6,
  };
  if (nextCursor) out.next_cursor = nextCursor;
  return out;
}


// ---------------------------------------------------------------- index/stats 落盘

function writeStats() {
  try {
    refreshSnapshotCost();
    const n = count.get().n;
    const total = db.prepare('SELECT COALESCE(SUM(size),0) AS b FROM files').get().b;
    const byTask = db.prepare(`SELECT task_id, COUNT(*) AS files, COALESCE(SUM(size),0) AS b
                               FROM files WHERE task_id IS NOT NULL GROUP BY task_id
                               ORDER BY files DESC LIMIT 100`).all();
    const dedupe = db.prepare('SELECT COALESCE(SUM(size * (refcount - 1)),0) AS b FROM files WHERE refcount > 1').get().b;
    const tsRow = db.prepare("SELECT v FROM meta WHERE k='last_event_ts'").get();
    const impRow = db.prepare("SELECT v FROM meta WHERE k='last_import_at'").get();
    // index_lag_s = 写事件产生 → 入库 的延迟，不是「多久没有新事件」。
    // 空闲时保持 0，否则会误导上层以为索引落后了。
    const lastEvent = tsRow ? Number(tsRow.v) : 0;
    const lastImport = impRow ? Number(impRow.v) : 0;
    const recRow = db.prepare("SELECT v FROM meta WHERE k='last_reconcile_at'").get();
    const now = Math.floor(Date.now() / 1000);
    const stats = {
      files: n,
      total_mb: Math.round((total / 1048576) * 10) / 10,
      by_task: byTask.map((r) => ({ task_id: r.task_id, files: r.files, mb: Math.round((r.b / 1048576) * 10) / 10 })),
      dedupe_saved_mb: Math.round((dedupe / 1048576) * 10) / 10,
      index_lag_s: lastEvent && lastImport ? Math.max(0, Math.min(lastImport - lastEvent, now - lastEvent)) : 0,
    };
    if (recRow) stats.last_reconcile_at = Number(recRow.v);
    fs.writeFileSync(STATS_FILE, JSON.stringify(stats) + '\n');

    const recent = db.prepare(`SELECT path,inode,size,mtime,ctime,kind,mime,sha256,task_id,tags,refcount
                               FROM files ORDER BY updated DESC LIMIT 200`).all();
    const lines = recent.map((r) => {
      const o = { path: r.path, size: r.size, mtime: r.mtime, ctime: r.ctime, kind: r.kind };
      if (r.inode) o.inode = r.inode;
      if (r.mime) o.mime = r.mime;
      if (r.sha256) o.sha256 = r.sha256;
      if (r.task_id) o.task_id = r.task_id;
      const tags = JSON.parse(r.tags || '[]');
      if (tags.length) o.tags = tags.slice(0, 8);
      if (r.refcount != null) o.refcount = r.refcount;
      return JSON.stringify(o);
    });
    fs.writeFileSync(RECENT_FILE, lines.join('\n') + (lines.length ? '\n' : ''));
  } catch (e) {
    log('stats 落盘失败', e.message);
  }
}

// ---------------------------------------------------------------- 主循环

const started = Date.now();

// 手动/定时对账模式：跑完就退出，不启动任何定时器
if (process.argv.includes('--reconcile')) {
  try {
    bootstrap();
    const rc = reconcile();
    try { writeStats(); } catch {}
    db.close();
    process.exit(rc);
  } catch (e) {
    audit({ ts: Math.floor(Date.now() / 1000), event: 'reconcile_crash', error: String(e.message || e) });
    process.exit(1);
  }
}

bootstrap();
log(`启动：db=${DB_PATH} offset=${offset} 已有 ${count.get().n} 条`);
const tick = setInterval(() => {
  try {
    let rounds = 0;
    while (importOnce() && rounds++ < 8) { /* 一次最多追 8 批 */ }
  } catch (e) { log('import 异常', e.message); }
}, TICK_MS);

const statsTimer = setInterval(writeStats, STATS_MS);
setTimeout(writeStats, 300);
const detectTimer = setInterval(() => {
  try { detectWalk(); } catch (e) { log('detect 异常', e.message); }
}, DETECT_MS);
setTimeout(() => { try { detectWalk(); } catch {} }, 800);

// ---------------------------------------------------------------- C 阶段：快照 / 恢复 / 产物晋升
//
// 四区模型（FILE-MANAGEMENT §3）：/work 可变区 → snapshot 备份 → /artifacts 不可变区。
// ext4 过渡期用 tar + zstd 兜底；btrfs 只留后端字段（backend=btrfs），暂不实现。
// 三个动作都写审计 + 索引，restore 后把 index_lag_s 归零。

const SNAP_DIR = process.env.AI_SNAP_DIR || '/var/lib/ai-host/snapshots';
const SNAP_BTRFS_DIR = process.env.AI_SNAP_BTRFS_DIR || '/var/lib/ai-host/snapshots-btrfs';
const CAS_DIR = process.env.AI_CAS_DIR || '/var/lib/ai-host/artifacts';
const SNAP_INDEX = path.join(SNAP_DIR, 'index.json');
const CAS_INDEX = path.join(CAS_DIR, 'index.json');

fs.mkdirSync(SNAP_DIR, { recursive: true });
fs.mkdirSync(SNAP_BTRFS_DIR, { recursive: true });
fs.mkdirSync(CAS_DIR, { recursive: true });

/// 判断某个路径所在挂载点的 fstype（取最长匹配的挂载点）
function mountOf(p) {
  try {
    const lines = fs.readFileSync('/proc/self/mounts', 'utf8').split('\n');
    let best = null;
    for (const l of lines) {
      const f = l.split(' ');
      if (f.length < 3) continue;
      const mp = f[1].replace(/\\040/g, ' ');
      const norm = mp === '/' ? '/' : mp.replace(/\/$/, '');
      if ((p === norm || p.startsWith(norm + '/')) && (!best || mp.length > best.mp.length)) {
        best = { mp, fstype: f[2] };
      }
    }
    return best;
  } catch {
    return null;
  }
}

/// btrfs 快照后端是否可用：@work 必须在 btrfs 上，且 btrfs 命令存在
function btrfsSnapshotSupported() {
  const m = mountOf(WORK_ROOT);
  if (!m || m.fstype !== 'btrfs') return false;
  if (String(process.env.AI_SNAPSHOT_BACKEND || '').toLowerCase() === 'tar') return false;
  return spawnSync('btrfs', ['--version'], { timeout: 5000 }).status === 0;
}

// ---------------------------------------------------------------- 快照保留策略
//
// 每次快照 O(1)、增量≈0 —— 正因为便宜，无限累积也不会被立刻发现，直到统计卡满。
// 所以硬性保留：默认最近 5 个 + 24h TTL；超出即删子卷并写审计 snapshot.pruned。
// 可被请求里的 keep_last / ttl_s 覆盖（运行时字段，默认值来自 env）。

const SNAP_KEEP = Number(process.env.AI_SNAP_KEEP || 5);
const SNAP_TTL_S = Number(process.env.AI_SNAP_TTL_S || 86400);

function subvolExclusiveKb(dir) {
  const r = spawnSync('btrfs', ['qgroup', 'show', '-reF', '--raw', dir], { timeout: 5000 });
  for (const line of String(r.stdout || '').split('\n')) {
    const f = line.trim().split(/\s+/);
    if (f.length >= 3 && /^0\/\d+$/.test(f[0])) {
      const v = Number(f[2]);
      if (Number.isFinite(v)) return Math.round(v / 1024);
    }
  }
  return 0;
}

/// 删除一个快照产物（btrfs 子卷先取消只读，tar 删归档）
function removeSnapshotArtifacts(s) {
  if (s.backend === 'btrfs') {
    const dir = path.join(SNAP_BTRFS_DIR, s.snapshot_id);
    if (fs.existsSync(dir)) {
      spawnSync('btrfs', ['property', 'set', '-ts', dir, 'ro', 'false'], { timeout: 10000 });
      const r = spawnSync('btrfs', ['subvolume', 'delete', dir], { timeout: 30000 });
      if (r.status !== 0) return String(r.stderr || '').slice(0, 160) || 'btrfs subvolume delete 失败';
    }
  } else {
    try { fs.rmSync(path.join(SNAP_DIR, `${s.snapshot_id}.tar.zst`), { force: true }); } catch {}
  }
  try { fs.rmSync(path.join(SNAP_DIR, `${s.snapshot_id}.manifest.json`), { force: true }); } catch {}
  try {
    db.prepare('DELETE FROM files WHERE tags LIKE ?').run(`%"snapshot:${s.snapshot_id}"%`);
  } catch {}
  return null;
}

function pruneSnapshots(keepIn, ttlIn) {
  const keep = Math.max(1, Math.min(50, Number(keepIn) || SNAP_KEEP));
  const ttlS = Math.max(60, Number(ttlIn) || SNAP_TTL_S);
  const idx = readJsonSafe(SNAP_INDEX, { total: 0, snapshots: [] });
  const now = Math.floor(Date.now() / 1000);
  const sorted = idx.snapshots.slice().sort((a, b) => b.created_at - a.created_at);
  const kept = [];
  const toPrune = [];
  sorted.forEach((s, i) => {
    const expired = now - s.created_at > ttlS;
    if (i < keep && !expired) kept.push(s);
    else toPrune.push(s);
  });
  if (!toPrune.length) return { pruned: 0, kept: kept.length };

  const prunedIds = [];
  const failed = [];
  for (const s of toPrune) {
    const err = removeSnapshotArtifacts(s);
    if (err) { failed.push(s); log(`快照清理失败 ${s.snapshot_id}: ${err}`); }
    else prunedIds.push(s.snapshot_id);
  }
  const next = sorted.filter((s) => kept.includes(s) || failed.includes(s));
  idx.snapshots = next;
  idx.total = next.length;
  writeJsonAtomic(SNAP_INDEX, idx);
  if (prunedIds.length) {
    audit({
      ts: now, event: 'snapshot.pruned', count: prunedIds.length, ids: prunedIds,
      keep, ttl_s: ttlS, failed: failed.length,
    });
    log(`快照清理：删除 ${prunedIds.length} 个（保留 ${kept.length}，Ttl ${ttlS}s）`);
  }
  return { pruned: prunedIds.length, kept: kept.length, failed: failed.length };
}

/// 把每个快照的 entries / exclusive_kb 刷新进 index.json（/ai/fs/snapshots 与 quota 都能看到成本）
function refreshSnapshotCost() {
  const idx = readJsonSafe(SNAP_INDEX, { total: 0, snapshots: [] });
  let changed = false;
  for (const s of idx.snapshots) {
    const m = readJsonSafe(path.join(SNAP_DIR, `${s.snapshot_id}.manifest.json`), null);
    const entries = m && Array.isArray(m.entries) ? m.entries.length : (s.entries || 0);
    let exclKb;
    if (s.backend === 'btrfs') {
      exclKb = subvolExclusiveKb(path.join(SNAP_BTRFS_DIR, s.snapshot_id));
    } else {
      try {
        exclKb = Math.round(fs.statSync(path.join(SNAP_DIR, `${s.snapshot_id}.tar.zst`)).size / 1024);
      } catch { exclKb = s.exclusive_kb || 0; }
    }
    if (s.entries !== entries || s.exclusive_kb !== exclKb) {
      s.entries = entries;
      s.exclusive_kb = exclKb;
      changed = true;
    }
  }
  if (changed) writeJsonAtomic(SNAP_INDEX, idx);
  return idx;
}

function readJsonSafe(p, dflt) {
  try { return JSON.parse(fs.readFileSync(p, 'utf8')); } catch { return dflt; }
}
function writeJsonAtomic(p, obj) {
  const tmp = `${p}.tmp.${process.pid}`;
  fs.writeFileSync(tmp, JSON.stringify(obj));
  fs.renameSync(tmp, p);
}
function sha256File(p) {
  return crypto.createHash('sha256').update(fs.readFileSync(p)).digest('hex');
}
function walkFiles(base, rel = '') {
  const out = [];
  let entries = [];
  try { entries = fs.readdirSync(path.join(base, rel), { withFileTypes: true }); } catch { return out; }
  for (const e of entries) {
    const r = rel ? `${rel}/${e.name}` : e.name;
    const abs = path.join(base, r);
    let st;
    try { st = fs.lstatSync(abs); } catch { continue; }
    if (st.isDirectory()) out.push(...walkFiles(base, r));
    else if (st.isFile()) out.push({ rel: r, abs, size: st.size, mtime: Math.floor(st.mtimeMs / 1000) });
  }
  return out;
}

function snapshot(req) {
  const task = String(req.task_id || '');
  if (!/^t[0-9a-z_]{1,31}$/.test(task)) return { error: 'EINVAL: task_id 非法' };
  const base = path.join(WORK_ROOT, task);
  if (!fs.existsSync(base)) return { error: 'ENOENT: /work/' + task };
  const wanted = Array.isArray(req.paths) && req.paths.length ? req.paths : null;
  let files = walkFiles(base);
  if (wanted) {
    const set = new Set(wanted.map((p) => String(p).replace(/^\/+/, '')));
    files = files.filter((f) => [...set].some((w) => f.rel === w || f.rel.startsWith(w + '/')));
  }
  if (!files.length) return { error: 'ENOENT: 快照范围内没有文件' };
  const id = 'snap_' + crypto.randomBytes(6).toString('hex');
  const created = Math.floor(Date.now() / 1000);

  // ---- btrfs 后端（O(1) 子卷只读快照；@work 在 btrfs 上时默认走这条）----
  const useBtrfs = btrfsSnapshotSupported() && !wanted && req.backend !== 'tar';
  if (useBtrfs) {
    const t0 = process.hrtime.bigint();
    const dest = path.join(SNAP_BTRFS_DIR, id);
    const rs = spawnSync('btrfs', ['subvolume', 'snapshot', '-r', WORK_ROOT, dest], { timeout: 60000 });
    if (rs.status !== 0) {
      return { error: 'EIO: btrfs subvolume snapshot 失败: ' + String(rs.stderr || '').slice(0, 200) };
    }
    const took_ms = Number(process.hrtime.bigint() - t0) / 1e6;
    const manifest = {
      snapshot_id: id, task_id: task, created_at: created, backend: 'btrfs',
      archive: dest, label: req.label || null, reason: req.reason || null,
      entries: files.map((f) => ({ path: `/work/${task}/${f.rel}`, size: f.size, mtime: f.mtime })),
    };
    writeJsonAtomic(path.join(SNAP_DIR, `${id}.manifest.json`), manifest);
    const idx = readJsonSafe(SNAP_INDEX, { total: 0, snapshots: [] });
    idx.snapshots.unshift({
      snapshot_id: id, task_id: task, created_at: created, backend: 'btrfs',
      bytes_changed: files.reduce((s, f) => s + f.size, 0), label: req.label || undefined,
      entries: files.length, exclusive_kb: subvolExclusiveKb(dest),
    });
    idx.total = idx.snapshots.length;
    idx.snapshots = idx.snapshots.slice(0, 200);
    writeJsonAtomic(SNAP_INDEX, idx);
    // 保留策略：默认最近 5 个 + 24h TTL（可被请求字段覆盖）
    const pruned = pruneSnapshots(req.keep_last, req.ttl_s);
    const now = Math.floor(Date.now() / 1000);
    for (const f of files) {
      upsert.run(`/work/${task}/${f.rel}`, 0, f.size, f.mtime, f.mtime, 'file',
        mimeOf(f.rel), task, JSON.stringify([`snapshot:${id}`]), 1, now);
    }
    upsertMeta.run('last_event_ts', String(now));
    upsertMeta.run('last_import_at', String(now));
    audit({ ts: now, event: 'snapshot.created', snapshot_id: id, task_id: task, entries: files.length,
      bytes: files.reduce((s, f) => s + f.size, 0), archive: dest, backend: 'btrfs', took_ms: Math.round(took_ms * 10) / 10,
      pruned: pruned.pruned, retained: pruned.kept });
    log(`btrfs 快照 ${id}：${files.length} 个文件，${took_ms.toFixed(1)}ms（清理 ${pruned.pruned} 个）`);
    return {
      snapshot_id: id, task_id: task, created_at: created, backend: 'btrfs',
      bytes_changed: files.reduce((s, f) => s + f.size, 0),
      paths: files.slice(0, 50).map((f) => `/work/${task}/${f.rel}`),
    };
  }
  const tarPath = path.join(SNAP_DIR, `${id}.tar`);
  const arch = path.join(SNAP_DIR, `${id}.tar.zst`);

  // 先打 tar（整目录时用 .，避免 10 万个参数），再用 node:zlib 的 zstd 压
  const args = ['-cf', tarPath, '-C', base];
  if (wanted) args.push(...wanted.map((p) => String(p).replace(/^\/+/, '')));
  else args.push('.');
  const r = spawnSync('tar', args, { timeout: 120000 });
  if (r.status !== 0) {
    try { fs.rmSync(tarPath, { force: true }); } catch {}
    return { error: 'EIO: tar 失败: ' + String(r.stderr || '').slice(0, 200) };
  }
  try {
    const raw = fs.readFileSync(tarPath);
    fs.writeFileSync(arch, zlib.zstdCompressSync(raw, {
      params: { [zlib.constants.ZSTD_c_compressionLevel]: 3 },
    }));
  } finally {
    try { fs.rmSync(tarPath, { force: true }); } catch {}
  }

  const manifest = {
    snapshot_id: id,
    task_id: task,
    created_at: created,
    backend: 'tar',
    label: req.label || null,
    reason: req.reason || null,
    entries: files.map((f) => ({ path: `/work/${task}/${f.rel}`, size: f.size, sha256: sha256File(f.abs), mtime: f.mtime })),
  };
  writeJsonAtomic(path.join(SNAP_DIR, `${id}.manifest.json`), manifest);

  const idx = readJsonSafe(SNAP_INDEX, { total: 0, snapshots: [] });
  idx.snapshots.unshift({
    snapshot_id: id, task_id: task, created_at: created, backend: 'tar',
    bytes_changed: files.reduce((s, f) => s + f.size, 0), label: req.label || undefined,
    entries: files.length, exclusive_kb: Math.round(fs.statSync(arch).size / 1024),
  });
  idx.total = idx.snapshots.length;
  idx.snapshots = idx.snapshots.slice(0, 200);
  writeJsonAtomic(SNAP_INDEX, idx);
  const prunedTar = pruneSnapshots(req.keep_last, req.ttl_s);

  const now = Math.floor(Date.now() / 1000);
  for (const f of files) {
    upsert.run(`/work/${task}/${f.rel}`, 0, f.size, f.mtime, f.mtime, 'file',
      mimeOf(f.rel), task, JSON.stringify([`snapshot:${id}`].slice(0, 8)), 1, now);
  }
  upsertMeta.run('last_event_ts', String(now));
  upsertMeta.run('last_import_at', String(now));
  audit({ ts: now, event: 'snapshot.created', snapshot_id: id, task_id: task, entries: files.length,
    bytes: manifest.entries.reduce((s, e) => s + e.size, 0), archive: arch, backend: 'tar',
    pruned: prunedTar.pruned, retained: prunedTar.kept });
  return {
    snapshot_id: id, task_id: task, created_at: created, backend: 'tar',
    bytes_changed: manifest.entries.reduce((s, e) => s + e.size, 0),
    paths: files.slice(0, 50).map((f) => `/work/${task}/${f.rel}`),
  };
}

function restore(req) {
  const task = String(req.task_id || '');
  const id = String(req.snapshot_id || '');
  if (req.confirm !== true) return { error: 'EINVAL: restore 必须带 confirm:true' };
  const metaP = path.join(SNAP_DIR, `${id}.manifest.json`);
  const meta = readJsonSafe(metaP, null);
  if (!meta) return { error: 'ENOENT: 快照不存在 ' + id };
  if (meta.task_id !== task) return { error: 'EINVAL: 快照不属于该任务' };

  // ---- btrfs 后端：从只读子卷快照 reflink 回灌（数据块 O(1)，改过的块才占空间）----
  if (meta.backend === 'btrfs') {
    const snapTask = path.join(SNAP_BTRFS_DIR, id, task);
    if (!fs.existsSync(snapTask)) return { error: 'ENOENT: 快照里没有任务 ' + task };
    const target = path.join(WORK_ROOT, task);
    const t0 = process.hrtime.bigint();
    fs.rmSync(target, { recursive: true, force: true });
    fs.mkdirSync(target, { recursive: true });
    const rc = spawnSync('cp', ['-a', '--reflink=always', `${snapTask}/.`, `${target}/`], { timeout: 120000 });
    if (rc.status !== 0) {
      return { error: 'EIO: reflink 回灌失败: ' + String(rc.stderr || '').slice(0, 200) };
    }
    const took = Number(process.hrtime.bigint() - t0) / 1e6;
    const now = Math.floor(Date.now() / 1000);
    const files = walkFiles(target);
    const seen = new Set();
    for (const f of files) {
      const logical = `/work/${task}/${f.rel}`;
      seen.add(logical);
      upsert.run(logical, 0, f.size, f.mtime, f.mtime, 'file', mimeOf(f.rel), task, '[]', 1, now);
    }
    const rows = db.prepare("SELECT path FROM files WHERE path LIKE ? ESCAPE '\\'").all(escapeLike(`/work/${task}`) + '/%');
    for (const r of rows) if (!seen.has(r.path)) delOne.run(r.path);
    upsertMeta.run('last_event_ts', String(now));
    upsertMeta.run('last_import_at', String(now));
    audit({ ts: now, event: 'snapshot.restored', snapshot_id: id, task_id: task, files: files.length,
      backend: 'btrfs', took_ms: Math.round(took * 10) / 10 });
    log(`btrfs 回滚 ${id}：${files.length} 个文件，${took.toFixed(1)}ms`);
    return { ok: true, snapshot_id: id, task_id: task, restored: files.length, index_lag_s: 0, backend: 'btrfs' };
  }
  const arch = path.join(SNAP_DIR, `${id}.tar.zst`);
  const tarPath = path.join(SNAP_DIR, `${id}.restore.tar`);
  try {
    fs.writeFileSync(tarPath, zlib.zstdDecompressSync(fs.readFileSync(arch)));
    const base = path.join(WORK_ROOT, task);
    fs.mkdirSync(base, { recursive: true });
    const args = ['-xf', tarPath, '-C', base];
    if (Array.isArray(req.paths) && req.paths.length) args.push(...req.paths.map((p) => String(p).replace(/^\/+/, '')));
    const r = spawnSync('tar', args, { timeout: 120000 });
    if (r.status !== 0) return { error: 'EIO: tar -xf 失败: ' + String(r.stderr || '').slice(0, 200) };
  } finally {
    try { fs.rmSync(tarPath, { force: true }); } catch {}
  }
  // 恢复后把库里的行对齐（文件由 tar 直接写 backend，不经过 FUSE 事件）
  const now = Math.floor(Date.now() / 1000);
  let n = 0;
  for (const e of meta.entries) {
    const rel = e.path.replace(`/work/${task}/`, '');
    const abs = path.join(WORK_ROOT, task, rel);
    let st;
    try { st = fs.statSync(abs); } catch { continue; }
    upsert.run(e.path, Number(st.ino), st.size, Math.floor(st.mtimeMs / 1000), Math.floor(st.mtimeMs / 1000),
      'file', mimeOf(e.path), task, '[]', 1, now);
    n++;
  }
  upsertMeta.run('last_event_ts', String(now));
  upsertMeta.run('last_import_at', String(now));
  audit({ ts: now, event: 'snapshot.restored', snapshot_id: id, task_id: task, files: n });
  return { ok: true, snapshot_id: id, task_id: task, restored: n, index_lag_s: 0 };
}

function promote(req) {
  const task = String(req.task_id || '');
  if (!/^t[0-9a-z_]{1,31}$/.test(task)) return { error: 'EINVAL: task_id 非法' };
  const src = String(req.source_path || '');
  const abs = src.startsWith('/work/') ? backendOf(src) : path.join(WORK_ROOT, task, src);
  if (!abs) return { error: 'EINVAL: source_path 非法' };
  let st;
  try { st = fs.statSync(abs); } catch { return { error: 'ENOENT: ' + src }; }
  if (!st.isFile()) return { error: 'EINVAL: 只支持普通文件' };
  const sha = sha256File(abs);
  const casFile = path.join(CAS_DIR, sha);
  const idx = readJsonSafe(CAS_INDEX, { items: {} });
  const prev = idx.items[sha];
  const now = Math.floor(Date.now() / 1000);
  let dedupe = false;
  if (prev && fs.existsSync(casFile)) {
    dedupe = true;
  } else {
    const tmp = `${casFile}.tmp.${process.pid}`;
    try {
      // 同一文件系统优先硬链接，真正不额外占空间
      try { fs.linkSync(abs, tmp); } catch { fs.copyFileSync(abs, tmp); }
      fs.chmodSync(tmp, 0o444);
      fs.renameSync(tmp, casFile);
    } finally {
      try { fs.rmSync(tmp, { force: true }); } catch {}
    }
  }
  const refcount = (prev ? prev.refcount : 0) + 1;
  idx.items[sha] = {
    refcount, size: st.size, first_promoted_at: prev ? prev.first_promoted_at : now,
    last_promoted_at: now,
    tasks: [...new Set([...(prev ? prev.tasks || [] : []), req.owner_task_id || task])].slice(0, 50),
    tags: req.tags || (prev ? prev.tags : []) || [],
  };
  writeJsonAtomic(CAS_INDEX, idx);
  upsert.run(`/artifacts/${sha}`, 0, st.size, now, now, 'file',
    mimeOf(src), req.owner_task_id || task, JSON.stringify((req.tags || []).slice(0, 8)), refcount, now);
  audit({ ts: now, event: 'artifact.promoted', sha256: sha, task_id: task, source: src,
    size: st.size, refcount, dedupe_hit: dedupe });
  return {
    ok: true, sha256: sha, artifact_path: `/artifacts/${sha}`,
    dedupe_hit: dedupe, refcount, size_mb: Math.round((st.size / 1048576) * 10) / 10,
  };
}


// ---------------------------------------------------------------- 任务六态（/ai/tasks/*）
//
// 状态机是权威实现：DESKTOP-UI §3 的六态与迁移表。非法迁移一律拒绝 + 审计。
// 状态落 /var/lib/ai-host/tasks/<id>/state.json（@state 子卷）。
const TASKS_DIR = process.env.AI_TASKS_DIR || '/var/lib/ai-host/tasks';
const TASK_STATES = ['waiting', 'running', 'paused', 'manual', 'done', 'cancelled'];
// 与 docs/specs/DESKTOP-UI.md §3.2 对齐：paused / manual 也允许人确认完成；
// approve 走 ctl 时与 /ai/tasks/<id>/approve 同一条闸门（必须带 req_id + actor=human）
const TASK_TRANSITIONS = {
  waiting: { approve: 'running', takeover: 'manual', stop: 'cancelled' },
  running: { pause: 'paused', stop: 'cancelled', takeover: 'manual', complete: 'done', request_handoff: 'waiting' },
  paused: { resume: 'running', stop: 'cancelled', takeover: 'manual', complete: 'done' },
  manual: { handback: 'running', stop: 'cancelled', complete: 'done' },
  done: {},
  cancelled: {},
};

fs.mkdirSync(TASKS_DIR, { recursive: true });

function taskPath(id) { return path.join(TASKS_DIR, id); }
function taskRead(id) {
  try { return JSON.parse(fs.readFileSync(path.join(taskPath(id), 'state.json'), 'utf8')); } catch { return null; }
}
function taskWrite(st) {
  fs.mkdirSync(taskPath(st.task_id), { recursive: true });
  writeJsonAtomic(path.join(taskPath(st.task_id), 'state.json'), st);
}
function taskAudit(task_id, action, scope, result, extra = {}) {
  audit({ ts: Math.floor(Date.now() / 1000), event: 'task.' + action, task_id, action, scope: scope || null, result, ...extra });
}
function newTaskId() {
  // 必须同时满足：契约 task_id + workfs 的顶层目录规则（t[0-9a-z_]{1,31}）
  return `t${Date.now().toString(36)}${crypto.randomBytes(3).toString('hex')}`;
}

function taskNew(req) {
  const label = String(req.label || '').trim();
  if (!/^[A-Z0-9_]{1,32}$/.test(label)) return { error: 'EINVAL: label 必须是大写短标签（^[A-Z0-9_]{1,32}$）' };
  const goal = String(req.goal || req.prompt || '').trim();
  if (!goal) return { error: 'EINVAL: goal/prompt 必填' };
  const kind = ['files', 'browser', 'shell', 'mixed'].includes(req.kind) ? req.kind : 'files';
  const scopes = Array.isArray(req.scopes) ? req.scopes.slice(0, 50).map(String) : [];
  const id = newTaskId();
  const now = Math.floor(Date.now() / 1000);

  // L1（只读 scope 内的文件）自动放行；L2（写 /work 外、联网、发送、promote、
  // 浏览器/终端类）必须人工 approve —— AI 不能自己批准。
  const l2 = req.level === 'L2' || ['browser', 'shell', 'mixed'].includes(kind);
  const ttl = Math.max(60, Math.min(3600, Number(req.ttl_s) || 600));
  const st = {
    task_id: id, label, state: l2 ? 'waiting' : 'running', step: '0/0', elapsed_sec: 0,
    goal, scopes, result_dir: req.result_dir || `/work/${id}/results`, kind,
    level: l2 ? 'L2' : 'L1',
    approval: l2 ? {
      token: crypto.randomBytes(8).toString('hex'),
      scopes, ttl_s: ttl, requested_at: now, expires_at: now + ttl, approved_at: null,
    } : null,
    created_at: now, updated_at: now,
    history: [{ from: null, to: l2 ? 'waiting' : 'running', action: l2 ? 'request_approval' : 'create', ts: now, actor: 'ai' }],
  };
  taskWrite(st);
  taskAudit(id, l2 ? 'request_approval' : 'create', scopes, 'ok', { state: st.state, kind, level: st.level });
  return { task_id: id, created_at: now, approved: !l2, req_id: l2 ? st.approval.token : undefined };
}

function taskApprove(req) {
  const id = String(req.task_id || '');
  const st = taskRead(id);
  if (!st) return { error: 'ENOENT: 任务不存在 ' + id };
  if (st.state !== 'waiting' || !st.approval) {
    taskAudit(id, 'approve_denied', st.scopes, 'denied', { from: st.state, reason: 'not_waiting' });
    return { error: `EINVAL: 任务不在待审批态（当前 ${st.state}）` };
  }
  const now = Math.floor(Date.now() / 1000);
  if (st.approval.expires_at && now > st.approval.expires_at) {
    taskAudit(id, 'approve_denied', st.scopes, 'denied', { reason: 'expired' });
    return { error: 'EINVAL: 审批已过期' };
  }
  if (!req.token || req.token !== st.approval.token) {
    taskAudit(id, 'approve_denied', st.scopes, 'denied', { reason: 'bad_token' });
    return { error: 'EPERM: token 不匹配（AI 不能自己批准，必须由人带 token 批准）' };
  }
  if (req.actor && req.actor !== 'human') {
    taskAudit(id, 'approve_denied', st.scopes, 'denied', { reason: 'actor_not_human' });
    return { error: 'EPERM: approve 只能由人执行（actor=human）' };
  }
  st.state = 'running';
  st.updated_at = now;
  st.approval.approved_at = now;
  st.approval.approved_scopes = Array.isArray(req.scopes) ? req.scopes.slice(0, 50).map(String) : st.approval.scopes;
  st.history = (st.history || []).concat([{ from: 'waiting', to: 'running', action: 'approve', ts: now, actor: 'human', scopes: st.approval.approved_scopes }]).slice(-50);
  taskWrite(st);
  taskAudit(id, 'approve', st.approval.approved_scopes, 'ok', {
    from: 'waiting', to: 'running', ttl_s: st.approval.ttl_s,
    expires_at: st.approval.expires_at, actor: 'human',
  });
  return { ok: true, task_id: id, state: 'running', scopes: st.approval.approved_scopes, expires_at: st.approval.expires_at };
}

function taskCtl(req) {
  const id = String(req.task_id || '');
  const action = String(req.action || req.op || '');
  const actor = req.actor === 'human' ? 'human' : 'ai';
  const st = taskRead(id);
  if (!st) return { error: 'ENOENT: 任务不存在 ' + id };
  const from = st.state;

  // manual 是「人占着浏览器」的独占态：AI 的任何写入都必须被拒（不是提示词劝，是硬拒）
  if (from === 'manual' && actor !== 'human') {
    taskAudit(id, 'denied', st.scopes, 'denied', { from, action, reason: 'manual_locked', actor });
    return { error: 'EPERM: 任务处于 manual（人在操作），AI 必须停手（manual_locked）' };
  }

  const target = (TASK_TRANSITIONS[from] || {})[action];
  if (!target) {
    taskAudit(id, 'state_change_denied', st.scopes, 'denied', { from, action, reason: 'illegal_transition', actor });
    return { error: `EINVAL: 非法迁移 ${from} --${action}--> （允许：${Object.keys(TASK_TRANSITIONS[from] || {}).join('/') || '无，终态'}）` };
  }

  const now = Math.floor(Date.now() / 1000);

  // approve 经 ctl 走 L2 审批闸门：与 /ai/tasks/<id>/approve 同一条规则——
  // 必须由人执行、必须带 req_id（= /ai/tasks/new 回执里的 req_id = approval.token）、不能过期。
  // 之前 ctl 只查迁移表不查 token，AI 直接写 {"op":"approve"} 就能自批。
  if (action === 'approve') {
    if (actor !== 'human') {
      taskAudit(id, 'approve_denied', st.scopes, 'denied', { from, action, reason: 'actor_not_human', actor });
      return { error: 'EPERM: approve 只能由人执行（actor=human）' };
    }
    if (!st.approval) {
      taskAudit(id, 'approve_denied', st.scopes, 'denied', { from, action, reason: 'no_approval' });
      return { error: 'EINVAL: 该任务没有待审批单' };
    }
    if (st.approval.expires_at && now > st.approval.expires_at) {
      taskAudit(id, 'approve_denied', st.scopes, 'denied', { from, action, reason: 'expired' });
      return { error: 'EINVAL: 审批已过期' };
    }
    if (!req.req_id || req.req_id !== st.approval.token) {
      taskAudit(id, 'approve_denied', st.scopes, 'denied', { from, action, reason: 'bad_req_id', actor });
      return { error: 'EPERM: req_id 不匹配（approve 必须带 /ai/tasks/new 回执里的 req_id）' };
    }
  }

  // 接管 / 交还都是人的动作；交还还必须带 token（与接管时下发的一致）与 tab_origin
  if (action === 'request_handoff') {
    if (actor !== 'ai') {
      taskAudit(id, 'state_change_denied', st.scopes, 'denied', { from, action, reason: 'actor_not_ai', actor });
      return { error: 'EPERM: request_handoff 只能由 AI 发起' };
    }
    if (!req.tab_origin) {
      taskAudit(id, 'state_change_denied', st.scopes, 'denied', { from, action, reason: 'missing_tab_origin', actor });
      return { error: 'EINVAL: request_handoff 必须带 tab_origin（域名）' };
    }
    st.handoff_token = crypto.randomBytes(8).toString('hex');
    st.handoff = { requested_at: Math.floor(Date.now() / 1000), tab_origin: req.tab_origin, reason: req.reason || 'captcha' };
  }

  if (action === 'takeover') {
    if (actor !== 'human') {
      taskAudit(id, 'state_change_denied', st.scopes, 'denied', { from, action, reason: 'actor_not_human', actor });
      return { error: 'EPERM: takeover 只能由人执行（actor=human）' };
    }
    if (st.handoff_token && req.token !== st.handoff_token) {
      taskAudit(id, 'state_change_denied', st.scopes, 'denied', { from, action, reason: 'bad_handoff_token', actor });
      return { error: 'EPERM: takeover token 不匹配' };
    }
  }
  if (action === 'handback') {
    if (actor !== 'human') {
      taskAudit(id, 'state_change_denied', st.scopes, 'denied', { from, action, reason: 'actor_not_human', actor });
      return { error: 'EPERM: handback 只能由人执行（actor=human）' };
    }
    if (!req.token || req.token !== st.handoff_token) {
      taskAudit(id, 'state_change_denied', st.scopes, 'denied', { from, action, reason: 'bad_handoff_token', actor });
      return { error: 'EPERM: handback token 不匹配' };
    }
    if (!req.tab_origin) {
      taskAudit(id, 'state_change_denied', st.scopes, 'denied', { from, action, reason: 'missing_tab_origin', actor });
      return { error: 'EINVAL: handback 必须带 tab_origin（域名）' };
    }
  }

  st.state = target;
  st.updated_at = now;
  if (action === 'approve' && st.approval) {
    st.approval.approved_at = now;
    st.approval.approved_scopes = Array.isArray(req.scopes) ? req.scopes.slice(0, 50).map(String) : st.approval.scopes;
  }
  if (action === 'takeover') {
    if (!st.handoff_token) st.handoff_token = crypto.randomBytes(8).toString('hex');
    st.handoff = { ...(st.handoff || {}), taken_at: now, tab_origin: req.tab_origin || st.handoff?.tab_origin || null };
  }
  if (action === 'handback') {
    st.handoff = { ...(st.handoff || {}), returned_at: now, tab_origin: req.tab_origin };
  }
  st.history = (st.history || []).concat([{ from, to: target, action, ts: now, actor, reason: req.reason || null }]).slice(-50);
  taskWrite(st);
  // 每次迁移都落一条状态变更（不止 approve）
  taskAudit(id, 'state_changed', st.scopes, 'ok', {
    from, to: target, actor, action,
    tab_origin: req.tab_origin || null, reason: req.reason || null,
  });
  return {
    ok: true, task_id: id, from, state: target,
    ...(['takeover', 'request_handoff'].includes(action) && st.handoff_token
      ? { handoff_token: st.handoff_token, tab_origin: st.handoff?.tab_origin ?? null }
      : {}),
  };
}

// ---------------------------------------------------------------- socket 服务
//
// systemd socket activation：LISTEN_FDS=1 时 ListenStream 的 fd 就是 3。
// 空闲 AI_IDLE_SECS（默认 60s）后 exit(0)，socket 仍由 systemd 持有，
// 下一次连接自动拉起 —— 这样 4GB 机上空转时不占任何内存。

const SOCK_PATH = process.env.AI_WORKSPACED_SOCK || '/run/ai-host/workspaced.sock';
const IDLE_MS = Number(process.env.AI_IDLE_SECS || 60) * 1000;
let lastActivity = Date.now();

function handleConn(raw, sock) {
  lastActivity = Date.now();
  try {
    let req = {};
    try { req = JSON.parse((raw || '').trim() || '{}'); } catch {}
    // 任何连接都先把 spool 追平（wake 与 query 同一路径，语义简单）
    let rounds = 0;
    while (importOnce() && rounds++ < 8) { /* 追 8 批封顶 */ }
    if (req.op === 'query') {
      const res = runQuery(req);
      if (res.error) {
        audit({ ts: Math.floor(Date.now() / 1000), event: 'files_query_denied', reason: res.error, query: req });
        res.items = [];
        res.returned = 0;
        res.has_more = false;
        delete res.error;
      }
      sock.end(JSON.stringify(res) + '\n');
    } else if (req.op === 'snapshot') {
      sock.end(JSON.stringify(snapshot(req)) + '\n');
    } else if (req.op === 'restore') {
      sock.end(JSON.stringify(restore(req)) + '\n');
    } else if (req.op === 'promote') {
      sock.end(JSON.stringify(promote(req)) + '\n');
    } else if (req.op === 'task_new') {
      sock.end(JSON.stringify(taskNew(req)) + '\n');
    } else if (req.op === 'task_approve') {
      sock.end(JSON.stringify(taskApprove(req)) + '\n');
    } else if (req.op === 'task_ctl') {
      sock.end(JSON.stringify(taskCtl(req)) + '\n');
    } else if (req.op === 'stats') {
      writeStats();
      sock.end(JSON.stringify({ ok: true }) + '\n');
    } else {
      // wake：导入已在上方完成，回一个小 ACK
      sock.end('{"ok":true}\n');
    }
  } catch (e) {
    log('连接处理异常', e.message);
    try { sock.end('{"error":"internal"}\n'); } catch {}
  }
  lastActivity = Date.now();
}

const server = net.createServer((sock) => {
  sock.setEncoding('utf8');
  let buf = '';
  sock.on('data', (d) => {
    buf += d;
    if (buf.length > 4 * 1024 * 1024) sock.destroy();
  });
  sock.on('end', () => handleConn(buf, sock));
  sock.on('error', () => { /* 客户端提前断开不算错 */ });
});

const useActivation = process.env.LISTEN_FDS === '1' && Number(process.env.LISTEN_PID || process.pid) === process.pid;
if (useActivation) {
  server.listen({ fd: 3 }, () => log('socket 已就绪（systemd activation, fd=3）'));
} else {
  try { fs.rmSync(SOCK_PATH, { force: true }); } catch {}
  fs.mkdirSync(path.dirname(SOCK_PATH), { recursive: true });
  server.listen(SOCK_PATH, () => log(`socket 已监听 ${SOCK_PATH}（手动模式）`));
}

// 空闲退出：先把 spool 追平、stats 落盘，再 exit(0)
const idleTimer = setInterval(() => {
  if (Date.now() - lastActivity <= IDLE_MS) return;
  try {
    let rounds = 0;
    while (importOnce() && rounds++ < 8) { /* 收尾追平 */ }
  } catch {}
  try { writeStats(); } catch {}
  log(`空闲 ${Math.round(IDLE_MS / 1000)}s，退出（socket 仍由 systemd 持有）`);
  try { db.close(); } catch {}
  process.exit(0);
}, 1000);

function shutdown(sig) {
  log(`收到 ${sig}，退出`);
  clearInterval(tick); clearInterval(statsTimer); clearInterval(detectTimer); clearInterval(idleTimer);
  try { server.close(); } catch {}
  try { db.close(); } catch {}
  process.exit(0);
}
process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));
process.on('uncaughtException', (e) => { log('未捕获异常', e.stack || e.message); audit({ ts: Math.floor(Date.now() / 1000), event: 'workspaced_crash', error: String(e.message) }); process.exit(1); });
