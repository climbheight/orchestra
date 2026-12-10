#!/usr/bin/env node
/**
 * orchestra · 通用多角色协作常驻状态服务
 *
 * 与具体项目无关：项目路径、relay 目录、角色、端口、下属会话全部由 config 驱动。
 *   node service.mjs --config <path>/orchestra.config.json
 *
 * 职责：
 *   1. 轮询 <projectRoot>/<relayDir>/<role>/inbox/*.json，把消息归并成任务事件
 *   2. 轮询下属进程存活（按 sessionId 或自定义匹配串）
 *   3. 原子写 <stateDir>/state.json
 *   4. 提供本地只读 HTTP：/health /state /pending /task/:id /agents
 *
 * 只依赖 Node 内置模块，无第三方包。
 */
import { createServer } from 'node:http';
import {
  existsSync, mkdirSync, readdirSync, readFileSync, statSync,
  writeFileSync, renameSync, appendFileSync,
} from 'node:fs';
import { join, dirname, isAbsolute, resolve } from 'node:path';
import { execFile } from 'node:child_process';

function argOf(name, fallback) {
  const i = process.argv.indexOf(name);
  return i > -1 && process.argv[i + 1] ? process.argv[i + 1] : fallback;
}

const CONFIG_PATH = resolve(
  argOf('--config', process.env.ORCH_CONFIG || join(process.cwd(), 'orchestra.config.json')),
);

function die(msg) {
  console.error(`[orchestra] ${msg}`);
  process.exit(1);
}

function readJson(path, fallback = null) {
  try { return JSON.parse(readFileSync(path, 'utf8')); } catch { return fallback; }
}

const cfgRaw = readJson(CONFIG_PATH);
if (!cfgRaw) die(`config not found or invalid: ${CONFIG_PATH}`);

const CFG_DIR = dirname(CONFIG_PATH);
const cfg = {
  name: cfgRaw.name || 'orchestra',
  projectRoot: isAbsolute(cfgRaw.projectRoot || '.') ? cfgRaw.projectRoot : join(CFG_DIR, cfgRaw.projectRoot || '.'),
  relayDir: cfgRaw.relayDir || 'relay',
  stateDir: isAbsolute(cfgRaw.stateDir || '.orchestra') ? cfgRaw.stateDir : join(CFG_DIR, cfgRaw.stateDir || '.orchestra'),
  port: Number(cfgRaw.port || 7788),
  bind: cfgRaw.bind || '127.0.0.1',
  pollMs: Number(cfgRaw.pollMs || 2000),
  procPollMs: Number(cfgRaw.procPollMs || 10000),
  procMatch: cfgRaw.procMatch || 'doubao-cli',
  roles: Array.isArray(cfgRaw.roles) && cfgRaw.roles.length ? cfgRaw.roles : ['decision', 'builder', 'reviewer'],
  agents: cfgRaw.agents || {},
  metaFile: cfgRaw.metaFile || 'meta.json',
};

const RELAY = isAbsolute(cfg.relayDir) ? cfg.relayDir : join(cfg.projectRoot, cfg.relayDir);
const OUT = cfg.stateDir;
const STATE_PATH = join(OUT, 'state.json');
const META_PATH = isAbsolute(cfg.metaFile) ? cfg.metaFile : join(OUT, cfg.metaFile);
const LOG_PATH = join(OUT, 'service.log');
const PID_PATH = join(OUT, 'service.pid');
const BOOT_AT = new Date().toISOString();

mkdirSync(OUT, { recursive: true });
if (!existsSync(RELAY)) die(`relay dir not found: ${RELAY}（先跑 init.ps1 初始化）`);

function log(msg) {
  try { appendFileSync(LOG_PATH, `[${new Date().toISOString()}] ${msg}\n`); } catch { /* ignore */ }
}

function writeJsonAtomic(path, obj) {
  const tmp = `${path}.tmp`;
  writeFileSync(tmp, JSON.stringify(obj, null, 2), 'utf8');
  renameSync(tmp, path);
}

function loadMeta() {
  const fallback = { version: 1, active: {}, tasks: {}, roles: {} };
  const meta = readJson(META_PATH, fallback) || fallback;
  meta.active = meta.active || {};
  meta.tasks = meta.tasks || {};
  return meta;
}

function scanInbox(role) {
  const dir = join(RELAY, role, 'inbox');
  if (!existsSync(dir)) return [];
  const out = [];
  for (const name of readdirSync(dir)) {
    if (!name.endsWith('.json')) continue;
    const full = join(dir, name);
    const msg = readJson(full);
    if (!msg || !msg.id) continue;
    let mtime = 0;
    try { mtime = statSync(full).mtimeMs; } catch { /* ignore */ }
    out.push({ msg, mtime });
  }
  return out;
}

let procCache = { at: 0, bySession: {}, rows: [], needles: [] };

// 所有 agents.<role>.match 去重后交给 PowerShell 侧判定，避免把整条命令行传回来
// （Windows PowerShell 输出长字符串会按控制台宽度折行，截断后无法在 JS 侧做 includes）
function collectNeedles() {
  const set = new Set();
  for (const a of Object.values(cfg.agents)) {
    if (a && a.match) set.add(String(a.match));
  }
  return [...set];
}

function scanProcesses(pick) {
  const needles = collectNeedles();
  if (process.platform === 'win32') {
    const ps = process.env.SystemRoot
      ? join(process.env.SystemRoot, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe')
      : 'powershell.exe';
    const list = needles.map((n) => `'${String(n).replace(/'/g, "''")}'`).join(',');
    const script =
      "Get-CimInstance Win32_Process -Filter \"Name='node.exe'\" | " +
      `Where-Object { $_.CommandLine -like '*${cfg.procMatch}*' } | ` +
      "ForEach-Object { $s='-'; if ($_.CommandLine -match '--resume\\s+(\\S+)') { $s=$Matches[1] }; " +
      `$bits=''; foreach($n in @(${list})) { if ($_.CommandLine -like "*$n*") { $bits+='1' } else { $bits+='0' } }; ` +
      "\"$s|$($_.ProcessId)|$bits\" }";
    execFile(ps, ['-NoProfile', '-Command', script], { timeout: 8000 }, (err, stdout) => {
      const map = {};
      const rows = [];
      if (!err && stdout) {
        for (const line of stdout.split(/\r?\n/)) {
          const parts = line.trim().split('|');
          if (parts.length < 2) continue;
          const sess = parts[0].trim();
          const pid = Number(parts[1]);
          if (!pid) continue;
          rows.push({ pid, bits: parts[2] || '', args: '' });
          if (sess && sess !== '-') map[sess] = pid;
        }
      }
      pick(map, rows);
    });
    return;
  }
  // macOS / Linux：ps 的 args 列包含完整命令行，直接在本地判定
  execFile('ps', ['-eo', 'pid=,args='], { timeout: 8000 }, (err, stdout) => {
    const map = {};
    const rows = [];
    if (!err && stdout) {
      for (const line of stdout.split(/\r?\n/)) {
        if (!line.includes(cfg.procMatch)) continue;
        const m = line.trim().match(/^(\d+)\s+([\s\S]*)$/);
        if (!m) continue;
        const bits = needles.map((n) => (m[2].includes(n) ? '1' : '0')).join('');
        rows.push({ pid: Number(m[1]), bits, args: m[2] });
        const resume = m[2].match(/--resume\s+(\S+)/);
        if (resume) map[resume[1].trim()] = Number(m[1]);
      }
    }
    pick(map, rows);
  });
}

function refreshProcesses() {
  if (Date.now() - procCache.at < cfg.procPollMs) return procCache.bySession;
  scanProcesses((map, rows) => {
    procCache = { at: Date.now(), bySession: map, rows, needles: collectNeedles() };
    log(`process scan: sessions=${JSON.stringify(map)} procs=${rows.length} bits=${JSON.stringify(rows.map((r) => r.bits))}`);
  });
  return procCache.bySession;
}

function buildState() {
  const meta = loadMeta();
  const procs = refreshProcesses();
  const now = new Date().toISOString();
  const tasks = {};
  const pending = [];
  const questions = [];
  const seen = new Set();

  for (const [id, t] of Object.entries(meta.tasks)) {
    tasks[id] = {
      id,
      owner: t.owner || null,
      title: t.title || '',
      spec: t.spec || '',
      status: t.status || 'dispatched',
      phase: t.phase || null,
      dispatchedAt: t.dispatchedAt || null,
      lastEventAt: t.lastEventAt || null,
      events: [],
      questions: [],
    };
  }

  for (const role of cfg.roles) {
    for (const { msg, mtime } of scanInbox(role)) {
      if (seen.has(msg.id)) continue;
      seen.add(msg.id);
      const owner = msg.from;
      let taskId = meta.active[owner] || null;
      if (msg.task_id && tasks[msg.task_id]) taskId = msg.task_id;
      if (!taskId) taskId = `loose:${owner}`;
      if (!tasks[taskId]) {
        tasks[taskId] = {
          id: taskId, owner, title: '(未登记任务)', spec: '', status: 'running',
          phase: null, dispatchedAt: null, lastEventAt: null, events: [], questions: [],
        };
      }
      const task = tasks[taskId];
      const ev = {
        msgId: msg.id,
        type: msg.action_type,
        from: msg.from,
        to: msg.to,
        subject: msg.subject || '',
        status: msg.status,
        at: msg.created_at || new Date(mtime).toISOString(),
      };
      task.events.push(ev);
      if (ev.at > (task.lastEventAt || '')) task.lastEventAt = ev.at;

      if (msg.status === 'pending') {
        pending.push({
          id: msg.id, from: msg.from, to: msg.to, action_type: msg.action_type,
          task_id: taskId, subject: msg.subject || '', created_at: msg.created_at,
        });
      }

      if (msg.action_type === 'question') {
        const p = msg.payload || {};
        const q = {
          msgId: msg.id, taskId, from: msg.from,
          prompt: p.prompt || msg.subject || '',
          options: Array.isArray(p.options) ? p.options : [],
          suggested: p.suggested || null,
          impact: p.impact || '',
          blocking: p.blocking !== false,
          status: msg.status === 'pending' ? 'open' : 'answered',
          at: msg.created_at,
        };
        task.questions.push(q);
        if (q.blocking && q.status === 'open') questions.push(q);
      }
    }
  }

  for (const task of Object.values(tasks)) {
    task.events.sort((a, b) => (a.at > b.at ? 1 : -1));
    if (task.questions.some((q) => q.status === 'open')) {
      if (task.status === 'running' || task.status === 'dispatched') task.status = 'waiting';
    } else if (task.events.some((e) => e.type === 'done')) {
      if (task.status !== 'closed') task.status = 'delivered';
    } else if (task.events.some((e) => e.type === 'blocked')) {
      task.status = 'blocked';
    } else if (task.events.length && task.status === 'dispatched') {
      task.status = 'running';
    }
  }

  const agents = {};
  const claimed = new Set();
  for (const [role, a] of Object.entries(cfg.agents)) {
    const sid = a.sessionId || null;
    const pid = sid ? procs[sid] || null : null;
    if (pid) claimed.add(pid);
    agents[role] = {
      role,
      sessionId: sid,
      shell: a.shell || null,
      title: a.title || role,
      startCommand: a.startCommand || null,
      pid,
      alive: Boolean(pid),
      matchedBy: pid ? 'session' : null,
      activeTask: meta.active[role] || null,
    };
  }
  // 兜底：-p 启动的会话命令行里没有 --resume，用 agents.<role>.match 子串认领进程
  for (const [role, a] of Object.entries(cfg.agents)) {
    if (agents[role].pid || !a.match) continue;
    const idx = procCache.needles.indexOf(String(a.match));
    if (idx < 0) continue;
    const hit = procCache.rows.find((r) => !claimed.has(r.pid) && r.bits[idx] === '1');
    if (hit) {
      agents[role].pid = hit.pid;
      agents[role].alive = true;
      agents[role].matchedBy = 'match';
      claimed.add(hit.pid);
    }
  }

  return {
    version: 1,
    project: cfg.name,
    updatedAt: now,
    service: { pid: process.pid, port: cfg.port, startedAt: BOOT_AT, config: CONFIG_PATH },
    agents,
    tasks,
    pending,
    questions,
    counters: {
      tasks: Object.keys(tasks).length,
      pending: pending.length,
      openQuestions: questions.length,
    },
  };
}

function respond(res, code, body) {
  res.writeHead(code, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
  });
  res.end(typeof body === 'string' ? body : JSON.stringify(body, null, 2));
}

let lastState = null;

function tick() {
  try {
    lastState = buildState();
    writeJsonAtomic(STATE_PATH, lastState);
  } catch (err) {
    log(`tick failed: ${err && err.stack ? err.stack : err}`);
  }
}

const server = createServer((req, res) => {
  const url = new URL(req.url, `http://${cfg.bind}:${cfg.port}`);
  const state = lastState || buildState();
  if (url.pathname === '/health') {
    return respond(res, 200, {
      ok: true, project: cfg.name, pid: process.pid,
      uptime: Math.round(process.uptime()), updatedAt: state.updatedAt,
    });
  }
  if (url.pathname === '/state') return respond(res, 200, state);
  if (url.pathname === '/pending') {
    return respond(res, 200, { updatedAt: state.updatedAt, pending: state.pending, questions: state.questions });
  }
  if (url.pathname === '/agents') return respond(res, 200, state.agents);
  if (url.pathname.startsWith('/task/')) {
    const id = decodeURIComponent(url.pathname.slice('/task/'.length));
    const task = state.tasks[id];
    return task ? respond(res, 200, task) : respond(res, 404, { error: 'task not found', id });
  }
  return respond(res, 404, {
    error: 'not found',
    endpoints: ['/health', '/state', '/pending', '/agents', '/task/:id'],
  });
});

writeFileSync(PID_PATH, String(process.pid), 'utf8');
log(`boot pid=${process.pid} port=${cfg.port} project=${cfg.name} relay=${RELAY}`);
tick();
setInterval(tick, cfg.pollMs);
refreshProcesses();

server.listen(cfg.port, cfg.bind, () => {
  log(`http listening on ${cfg.bind}:${cfg.port}`);
  console.log(`orchestra[${cfg.name}] pid=${process.pid} http://${cfg.bind}:${cfg.port}`);
});

for (const sig of ['SIGINT', 'SIGTERM']) {
  process.on(sig, () => {
    log(`stop by ${sig}`);
    try { writeFileSync(PID_PATH, '', 'utf8'); } catch { /* ignore */ }
    process.exit(0);
  });
}
