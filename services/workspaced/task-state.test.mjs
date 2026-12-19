// workspaced 任务状态机回归测试（真起服务 + 走 unix socket，不 mock 状态机）
//
// 跑法（Linux / WSL，Node ≥ 22.5，需要 node:sqlite）：
//   /opt/node/bin/node services/workspaced/task-state.test.mjs
//
// 覆盖：L2 审批闸门（ctl approve 必须带 req_id + actor=human）· 六态迁移（含 paused/manual→complete）
//       · AI request_handoff → takeover → manual_locked → handback · 非法迁移拒绝。
import { spawn } from 'node:child_process';
import net from 'node:net';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const SCRIPT = process.argv[2] ?? fileURLToPath(new URL('./workspaced.mjs', import.meta.url));
const base = fs.mkdtempSync(path.join(os.tmpdir(), 'ws-test-'));
const sockPath = path.join(base, 'ws.sock');
const env = {
  ...process.env,
  AI_INDEX_DIR: path.join(base, 'index'),
  AI_WORK_ROOT: path.join(base, 'work'),
  AI_TASKS_DIR: path.join(base, 'tasks'),
  AI_WORKSPACED_SOCK: sockPath,
  AI_IDLE_SECS: '600',
  NODE_NO_WARNINGS: '1',
};
fs.mkdirSync(path.join(base, 'work'), { recursive: true });
const child = spawn(process.execPath, [SCRIPT], { env, stdio: ['ignore', 'pipe', 'pipe'] });
let logs = '';
child.stdout.on('data', (d) => { logs += d; });
child.stderr.on('data', (d) => { logs += d; });

function call(req) {
  return new Promise((resolve, reject) => {
    const s = net.connect(sockPath);
    let buf = '';
    s.setEncoding('utf8');
    s.on('data', (d) => { buf += d; });
    s.on('end', () => { try { resolve(JSON.parse(buf.trim())); } catch (e) { reject(new Error('bad reply: ' + buf)); } });
    s.on('error', reject);
    s.write(JSON.stringify(req));
    s.end();
  });
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function waitSock() {
  for (let i = 0; i < 100; i++) {
    if (fs.existsSync(sockPath)) return;
    await sleep(100);
  }
  throw new Error('socket not ready; logs=' + logs.slice(-800));
}

let failed = 0;
function check(name, cond, detail) {
  if (cond) { console.log('  ok   ' + name); }
  else { failed++; console.log('  FAIL ' + name + (detail ? ' :: ' + JSON.stringify(detail) : '')); }
}

try {
  await waitSock();

  // ---- L2 任务：approve 经 ctl 必须带 req_id + actor human（修复自批绕过） ----
  const n1 = await call({ op: 'task_new', label: 'DEMO_ORDER', goal: '整理本周订单', kind: 'browser', scopes: ['/work/demo'], ttl_s: 300 });
  check('L2 task_new waiting + req_id', n1.task_id && n1.approved === false && typeof n1.req_id === 'string' && n1.req_id.length >= 8, n1);
  const id1 = n1.task_id;

  const r1 = await call({ op: 'task_ctl', task_id: id1, action: 'approve', actor: 'human' });
  check('ctl approve without req_id denied', !r1.ok && /req_id/.test(r1.error || ''), r1);

  const r2 = await call({ op: 'task_ctl', task_id: id1, action: 'approve', actor: 'ai', req_id: n1.req_id });
  check('ctl approve actor=ai denied', !r2.ok && /EPERM/.test(r2.error || ''), r2);

  const r3 = await call({ op: 'task_ctl', task_id: id1, action: 'approve', actor: 'human', req_id: 'wrong-token-123' });
  check('ctl approve wrong req_id denied', !r3.ok && /EPERM/.test(r3.error || ''), r3);

  const r4 = await call({ op: 'task_ctl', task_id: id1, action: 'approve', actor: 'human', req_id: n1.req_id });
  check('ctl approve with req_id ok -> running', r4.ok === true && r4.state === 'running' && r4.from === 'waiting', r4);

  // ---- paused -> complete（与 DESKTOP-UI §3.2 对齐） ----
  const p1 = await call({ op: 'task_ctl', task_id: id1, action: 'pause', actor: 'human' });
  check('running -> paused', p1.ok === true && p1.state === 'paused', p1);
  const c1 = await call({ op: 'task_ctl', task_id: id1, action: 'complete', actor: 'human' });
  check('paused -> complete -> done', c1.ok === true && c1.state === 'done', c1);
  const bad = await call({ op: 'task_ctl', task_id: id1, action: 'resume', actor: 'human' });
  check('done -> resume rejected', !bad.ok && /EINVAL/.test(bad.error || ''), bad);

  // ---- handoff / takeover / manual_locked / handback / manual complete ----
  const n2 = await call({ op: 'task_new', label: 'L1_TASK', prompt: '看看文件', kind: 'files' });
  check('L1 task_new directly running', n2.task_id && n2.approved === true, n2);
  const id2 = n2.task_id;
  const st0 = JSON.parse(fs.readFileSync(path.join(base, 'tasks', id2, 'state.json'), 'utf8'));
  check('new L1 state running', st0.state === 'running', st0.state);

  const ho = await call({ op: 'task_ctl', task_id: id2, action: 'request_handoff', actor: 'ai', tab_origin: 'example.com', reason: 'captcha' });
  check('AI request_handoff -> waiting + handoff_token', ho.ok === true && ho.state === 'waiting' && typeof ho.handoff_token === 'string' && ho.tab_origin === 'example.com', ho);
  const ht = ho.handoff_token;

  const tkAi = await call({ op: 'task_ctl', task_id: id2, action: 'takeover', actor: 'ai', token: ht });
  check('takeover actor=ai denied', !tkAi.ok && /EPERM/.test(tkAi.error || ''), tkAi);
  const tkBad = await call({ op: 'task_ctl', task_id: id2, action: 'takeover', actor: 'human', token: 'bad-token-000' });
  check('takeover bad token denied', !tkBad.ok && /EPERM/.test(tkBad.error || ''), tkBad);
  const tk = await call({ op: 'task_ctl', task_id: id2, action: 'takeover', actor: 'human', token: ht, tab_origin: 'example.com' });
  check('takeover ok -> manual', tk.ok === true && tk.state === 'manual', tk);

  const locked = await call({ op: 'task_ctl', task_id: id2, action: 'pause', actor: 'ai' });
  check('AI write in manual -> manual_locked', !locked.ok && /manual_locked/.test(locked.error || ''), locked);

  const hbNoOrigin = await call({ op: 'task_ctl', task_id: id2, action: 'handback', actor: 'human', token: ht });
  check('handback without tab_origin denied', !hbNoOrigin.ok && /tab_origin/.test(hbNoOrigin.error || ''), hbNoOrigin);
  const hbBad = await call({ op: 'task_ctl', task_id: id2, action: 'handback', actor: 'human', token: 'bad-token-000', tab_origin: 'example.com' });
  check('handback bad token denied', !hbBad.ok && /EPERM/.test(hbBad.error || ''), hbBad);
  const hb = await call({ op: 'task_ctl', task_id: id2, action: 'handback', actor: 'human', token: ht, tab_origin: 'example.com' });
  check('handback ok -> running', hb.ok === true && hb.state === 'running', hb);

  const tk2 = await call({ op: 'task_ctl', task_id: id2, action: 'takeover', actor: 'human', token: ht, tab_origin: 'example.com' });
  check('takeover from running ok -> manual', tk2.ok === true && tk2.state === 'manual', tk2);
  const comp = await call({ op: 'task_ctl', task_id: id2, action: 'complete', actor: 'human' });
  check('manual -> complete -> done', comp.ok === true && comp.state === 'done', comp);

  // ---- 老路径 /ai/tasks/<id>/approve 仍可用 ----
  const n3 = await call({ op: 'task_new', label: 'APPROVE_FILE', prompt: '审批文件路径', kind: 'shell' });
  const okA = await call({ op: 'task_approve', task_id: n3.task_id, token: n3.req_id, actor: 'human' });
  check('task_approve with token ok', okA.ok === true && okA.state === 'running', okA);

  // ---- 非法状态迁移兜底 ----
  const stop1 = await call({ op: 'task_ctl', task_id: n3.task_id, action: 'stop', actor: 'human' });
  check('running -> stop -> cancelled', stop1.ok === true && stop1.state === 'cancelled', stop1);
  const revive = await call({ op: 'task_ctl', task_id: n3.task_id, action: 'resume', actor: 'human' });
  check('cancelled -> resume rejected', !revive.ok && /EINVAL/.test(revive.error || ''), revive);
} catch (e) {
  failed++;
  console.error('TEST ERROR:', e.stack || e);
  console.error('child logs tail:', logs.slice(-1500));
} finally {
  child.kill('SIGTERM');
  await sleep(300);
  try { child.kill('SIGKILL'); } catch {}
  try { fs.rmSync(base, { recursive: true, force: true }); } catch {}
}
console.log(failed === 0 ? 'ALL PASS' : `${failed} FAILED`);
process.exit(failed === 0 ? 0 : 1);
