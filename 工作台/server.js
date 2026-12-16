#!/usr/bin/env node
// Harness 工作台：三款工具的切换入口。
// 显示各项目的交接状态，一键用 Codex / Antigravity / Claude 打开项目，并复制好交接提示语。
// 只用 Node 自带模块，无需安装依赖；只监听本机 127.0.0.1，其他设备访问不到。
// 工作台本身不调用任何 AI 工具，也不改项目文件。
'use strict';

const http = require('http');
const fs = require('fs');
const path = require('path');
const os = require('os');
const { execFile, execFileSync } = require('child_process');

const PORT = Number(process.env.WORKBENCH_PORT || 4317);
const HOST = '127.0.0.1';
const HOME = os.homedir();
const DATA_DIR = path.join(HOME, '.harness-workbench');
const CONFIG_FILE = path.join(DATA_DIR, 'config.json');
const HANDOFF = '开发交接.md';
const OPEN_CMD = process.env.WORKBENCH_OPEN || 'open'; // macOS 的 open 命令；测试时可替换
const TOOLS = ['Codex', 'Antigravity', 'Claude'];

// ---------- 设置 ----------
const DEFAULT_CONFIG = {
  device: os.hostname().replace(/\.local$/, ''),
  scanRoots: [path.join(HOME, 'Projects')],
  projects: [],
  apps: {
    Codex: { app: 'Codex', openFolder: true },
    Antigravity: { app: 'Antigravity', openFolder: true },
    // Claude 桌面端不能直接带文件夹打开：工作台只打开 App，项目路径写在复制的提示语里
    Claude: { app: 'Claude', openFolder: false },
  },
  copyPrompt: true, // 切换时顺手复制接手提示语
  recent: {}, // 项目路径 -> { tool, at }
};

function loadConfig() {
  try {
    const s = JSON.parse(fs.readFileSync(CONFIG_FILE, 'utf8'));
    return { ...DEFAULT_CONFIG, ...s, apps: { ...DEFAULT_CONFIG.apps, ...(s.apps || {}) }, recent: s.recent || {} };
  } catch {
    return JSON.parse(JSON.stringify(DEFAULT_CONFIG));
  }
}
function saveConfig() {
  fs.mkdirSync(DATA_DIR, { recursive: true });
  fs.writeFileSync(CONFIG_FILE, JSON.stringify(config, null, 2));
}
let config = loadConfig();

const expandHome = (p) => (p && p.startsWith('~') ? path.join(HOME, p.slice(1)) : p);
const resolveDir = (p) => path.resolve(expandHome(String(p || '').trim()));

// ---------- App 是否已安装 ----------
function appInstalled(name) {
  if (process.platform !== 'darwin') return null; // 非 Mac 上无法判断
  return ['/Applications', path.join(HOME, 'Applications')].some((d) => fs.existsSync(path.join(d, name + '.app')));
}

// ---------- 项目 ----------
function isProject(dir) {
  try { return fs.statSync(path.join(dir, HANDOFF)).isFile(); } catch { return false; }
}

function readHandoff(dir) {
  let text = '';
  try { text = fs.readFileSync(path.join(dir, HANDOFF), 'utf8'); } catch {}
  const field = (key) => {
    const m = text.match(new RegExp('^\\s*' + key + '[：:]\\s*(.*?)\\s*$', 'm'));
    return m ? m[1] : '';
  };
  const section = (title) => {
    const m = text.match(new RegExp('^##\\s*' + title + '[^\\n]*\\n([\\s\\S]*?)(?=^##\\s|(?![\\s\\S]))', 'm'));
    return m ? m[1].trim() : '';
  };
  const tasks = section('分派表').split('\n').filter((l) => /^\s*\|/.test(l)).slice(2)
    .map((l) => l.trim().replace(/^\||\|$/g, '').split('|').map((c) => c.trim()))
    .filter((r) => r.some(Boolean));
  const count = (re) => tasks.filter((r) => re.test(r[5] || '')).length;
  const next = (section('断点与下一步').match(/下一步[：:]\s*(.+)/) || [])[1] || '';
  const nextClean = /^[.…\s]*$/.test(next) ? '' : next; // 模板里的“……”占位不显示
  return {
    name: field('项目') || path.basename(dir),
    lead: field('负责人'),
    mode: field('模式'),
    branch: field('约定分支'),
    writer: field('当前写入方'),
    next: nextClean,
    tasks: { total: tasks.length, review: count(/待负责人验收/), unfinished: count(/未完成/) },
    taskRows: tasks.map((r) => ({ id: r[0] || '', name: r[1] || '', tool: r[2] || '', status: r[5] || '' })),
    pendingDecisions: section('待负责人确认').split('\n').filter((l) => /^\s*-\s*\S/.test(l) && !/暂无/.test(l)).length,
  };
}

// 子任务：读 git worktree 列表里 task/<编号> 分支的工作文件夹和它的记录文件
function isWorktree(dir) { // 子任务文件夹的 .git 是一个文件而不是文件夹
  try { return fs.statSync(path.join(dir, '.git')).isFile(); } catch { return false; }
}
function readSubtasks(dir) {
  let out = '';
  try { out = execFileSync('git', ['worktree', 'list', '--porcelain'], { cwd: dir, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'], timeout: 5000 }); } catch { return []; }
  const list = [];
  let wt = null;
  for (const line of out.split('\n')) {
    if (line.startsWith('worktree ')) wt = line.slice(9);
    const m = line.match(/^branch refs\/heads\/task\/([A-Za-z0-9_-]+)$/);
    if (m && wt) {
      const id = m[1];
      let text = '';
      try { text = fs.readFileSync(path.join(wt, '.harness', '任务记录', id + '.md'), 'utf8'); } catch {}
      const f = (key) => { const r = text.match(new RegExp('^' + key + '[：:]\\s*(.*?)\\s*$', 'm')); return r ? r[1] : ''; };
      list.push({ id, path: wt, name: f('名称'), tool: f('执行工具'), scope: f('可改的文件'), status: f('状态') || '（无记录）', writer: f('当前写入方') });
    }
  }
  return list.sort((a, b) => a.id.localeCompare(b.id, 'en', { numeric: true }));
}

function listProjects() {
  const found = new Set();
  for (const p of config.projects) { const d = resolveDir(p); if (isProject(d)) found.add(d); }
  const walk = (dir, depth) => {
    if (depth > 2) return;
    let entries;
    try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
    if (entries.some((e) => e.isFile() && e.name === HANDOFF)) { if (!isWorktree(dir)) found.add(dir); return; }
    for (const e of entries) if (e.isDirectory() && !e.name.startsWith('.') && e.name !== 'node_modules') walk(path.join(dir, e.name), depth + 1);
  };
  for (const r of config.scanRoots) walk(resolveDir(r), 0);
  return [...found].map((dir) => ({ path: dir, ...readHandoff(dir), subtasks: readSubtasks(dir), recent: config.recent[dir] || null }))
    .sort((a, b) => ((b.recent && b.recent.at) || 0) - ((a.recent && a.recent.at) || 0) || a.name.localeCompare(b.name, 'zh'));
}

// ---------- 提示语（页面点击时直接填入并复制，保证浏览器允许写剪贴板） ----------
const TAKEOVER_TEMPLATE = [
  '接手项目“{name}”，项目文件夹：{path}',
  '先在项目根目录运行：.harness/交接检查.sh 接手 "{device}" "{tool}"',
  '结果是“通过”后，按 AGENTS.md 读《开发交接.md》，按“原始要求 → 最新变更 → 实际成果”向我复述一遍，然后等我的指示。',
  '结果是“待同步”时，把列出的问题原样告诉我，不要动手。',
].join('\n');
const SUBTASK_TEMPLATE = [
  '接手子任务 {id}（{name}），工作文件夹：{path}',
  '你是协作者：只改这些文件：{scope}。结果写在 .harness/任务记录/{id}.md，不改《开发交接.md》，不再调用其他工具。',
  '先在这个文件夹运行：.harness/交接检查.sh 接手 "{device}" "{tool}"',
  '做完先提交，再运行：.harness/交接检查.sh 交回。结果是“通过”就告诉我；是“待同步”就把问题原样告诉我。',
].join('\n');
const MERGE_TEMPLATE = [
  '子任务 {id}（{name}）已交回，请合并。在主项目文件夹运行：.harness/交接检查.sh 合并子任务 {id}',
  '合并前先看一下 .harness/任务记录/{id}.md 里的结果。结果原样告诉我；有冲突或验证没通过，不要自己硬改。',
].join('\n');
const HANDBACK_PROMPT = [
  '准备换工具。请先提交这一阶段的成果，再在项目根目录运行：.harness/交接检查.sh 交回',
  '把《开发交接.md》里的断点与下一步写清楚。结果是“通过”就告诉我“已同步”；是“待同步”就把问题原样告诉我。',
].join('\n');

// ---------- 打开 App ----------
function openApp(tool, dir) {
  const a = config.apps[tool];
  const args = ['-a', a.app];
  if (a.openFolder) args.push(dir);
  return new Promise((resolve) => {
    execFile(OPEN_CMD, args, { timeout: 15000 }, (err, stdout, stderr) => {
      if (!err) {
        // open 一般已经把 App 切到前台；再明确激活一次，防止它停在其他窗口后面
        if (process.platform === 'darwin') execFile('osascript', ['-e', `tell application "${a.app.replace(/"/g, '')}" to activate`], { timeout: 5000 }, () => {});
        return resolve({ ok: true });
      }
      const msg = String(stderr || err.message);
      resolve({ ok: false, error: /Unable to find application|can't find application/i.test(msg) ? `找不到名为“${a.app}”的 App。请在设置里改成正确的 App 名称。` : '打开失败：' + msg.trim() });
    });
  });
}

// ---------- HTTP ----------
function httpError(status, message) { const e = new Error(message); e.status = status; return e; }
function requireProject(p) {
  const dir = resolveDir(p);
  const ok = listProjects().some((x) => x.path === dir || x.subtasks.some((t) => t.path === dir));
  if (!ok) throw httpError(403, '这个项目不在工作台的项目列表里');
  return dir;
}
function requireTool(t) { if (!TOOLS.includes(t)) throw httpError(400, '未知的工具'); return t; }

const routes = {
  'GET /api/state': () => ({
    device: config.device,
    copyPrompt: config.copyPrompt !== false,
    scanRoots: config.scanRoots,
    apps: Object.fromEntries(TOOLS.map((t) => [t, { ...config.apps[t], installed: appInstalled(config.apps[t].app) }])),
    projects: listProjects(),
    projectsAdded: config.projects.map(resolveDir),
    takeoverTemplate: TAKEOVER_TEMPLATE,
    subtaskTemplate: SUBTASK_TEMPLATE,
    mergeTemplate: MERGE_TEMPLATE,
    handbackPrompt: HANDBACK_PROMPT,
  }),
  'POST /api/switch': async (body) => {
    const dir = requireProject(body.path);
    const tool = requireTool(body.tool);
    const result = await openApp(tool, dir);
    if (result.ok) { config.recent[dir] = { tool, at: Date.now() }; saveConfig(); }
    return result;
  },
  'POST /api/projects/add': async (body) => {
    const dir = resolveDir(body.path);
    if (!isProject(dir)) throw httpError(400, '这个文件夹里没有《开发交接.md》。先把项目协作模板解压进去。');
    if (!config.projects.includes(dir)) { config.projects.push(dir); saveConfig(); }
    return { ok: true };
  },
  'POST /api/projects/remove': async (body) => {
    const dir = resolveDir(body.path);
    config.projects = config.projects.filter((p) => resolveDir(p) !== dir);
    saveConfig();
    return { ok: true, stillScanned: listProjects().some((x) => x.path === dir) };
  },
  'POST /api/settings': async (body) => {
    if (typeof body.device === 'string' && body.device.trim()) config.device = body.device.trim();
    if (typeof body.copyPrompt === 'boolean') config.copyPrompt = body.copyPrompt;
    if (Array.isArray(body.scanRoots)) config.scanRoots = body.scanRoots.map((s) => String(s).trim()).filter(Boolean);
    if (body.apps && typeof body.apps === 'object') {
      for (const t of TOOLS) {
        const a = body.apps[t];
        if (a && typeof a.app === 'string' && a.app.trim()) config.apps[t] = { app: a.app.trim().replace(/\.app$/, ''), openFolder: !!a.openFolder };
      }
    }
    saveConfig();
    return { ok: true };
  },
};

function send(res, status, body, type = 'application/json; charset=utf-8') {
  res.writeHead(status, { 'Content-Type': type, 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff' });
  res.end(typeof body === 'string' || Buffer.isBuffer(body) ? body : JSON.stringify(body));
}
function readBody(req) {
  return new Promise((resolve, reject) => {
    let data = '';
    req.on('data', (c) => { data += c; if (data.length > 1e5) { reject(httpError(413, '内容太长')); req.destroy(); } });
    req.on('end', () => { try { resolve(data ? JSON.parse(data) : {}); } catch { reject(httpError(400, '格式不对')); } });
  });
}

const server = http.createServer(async (req, res) => {
  try {
    const url = new URL(req.url, `http://${HOST}`);
    const host = (req.headers.host || '').split(':')[0];
    if (!['127.0.0.1', 'localhost'].includes(host)) return send(res, 403, { error: '只能在本机访问' });
    if (req.method === 'GET' && (url.pathname === '/' || url.pathname === '/index.html')) {
      return send(res, 200, fs.readFileSync(path.join(__dirname, 'index.html')), 'text/html; charset=utf-8');
    }
    const handler = routes[`${req.method} ${url.pathname}`];
    if (!handler) return send(res, 404, { error: '没有这个地址' });
    // POST 必须带自定义请求头：别的网站伪造不了，防止被恶意网页借用
    if (req.method === 'POST' && req.headers['x-workbench'] !== '1') return send(res, 403, { error: '请求来源不对' });
    send(res, 200, await handler(req.method === 'POST' ? await readBody(req) : null));
  } catch (e) {
    send(res, e.status || 500, { error: e.message || '出错了' });
  }
});

server.on('error', (e) => {
  console.error(e.code === 'EADDRINUSE' ? `端口 ${PORT} 已被占用：工作台可能已在运行，直接打开 http://${HOST}:${PORT}` : e);
  process.exit(1);
});
server.listen(PORT, HOST, () => {
  console.log(`Harness 工作台已启动：http://${HOST}:${PORT}`);
  console.log(`设置保存在 ${CONFIG_FILE}`);
  console.log('关闭这个窗口或按 Ctrl+C 即可停止工作台。');
});
