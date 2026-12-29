// frpc：TOML 生成 + 二进制解析顺序 + 生命周期（F1/F2/F3/F4）
import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import { spawn, execFileSync } from 'node:child_process';
import { existsSync, openSync, closeSync, writeFileSync, writeSync, readFileSync, statSync, rmSync, mkdirSync, chmodSync } from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import { delimiter, dirname, join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

import {
  buildFrpcToml,
  createFrpcManager,
  findLastTunnelEvent,
  findReadyInLog,
  frpcLogPath,
  isProcessAlive,
  readLogLines,
  resolveFrpc,
  restartDelayMs,
  rotateLogFile,
  tunnelEventOf,
  CONFLICT_PATTERN,
  LOG_KEEP_BYTES,
  LOG_MAX_BYTES,
  LOG_PANEL_LINES,
  RESTART_BASE_MS,
  RESTART_MAX_MS,
} from '../lib/frpc.mjs';
import { loadConfig, paths, readState, updateConfig, writeState } from '../lib/config.mjs';
import { makeHome } from './helpers.mjs';

// 与 cwd 无关：从本文件位置解析包根（CI / 仓库根跑都一样）
const PKG_ROOT = dirname(dirname(fileURLToPath(import.meta.url)));

let home;
before(() => {
  home = makeHome();
});
after(() => home.cleanup());

function baseCfg(over = {}) {
  const cfg = loadConfig();
  return {
    ...cfg,
    hostId: 'home-9f3c1a2b',
    frp: {
      ...cfg.frp,
      enabled: true,
      serverAddr: 'home.dsh.example.com',
      serverPort: 7000,
      authToken: 'tok_ABC123',
      transport: 'tls',
      mode: 'subdomain',
      subdomain: 'home-9f3c1a2b',
      ...over,
    },
  };
}

test('frpc.toml（subdomain 模式）：包含契约 §6 全部必需行', () => {
  const toml = buildFrpcToml(baseCfg());
  const must = [
    'serverAddr = "home.dsh.example.com"',
    'serverPort = 7000',
    'auth.method = "token"',
    'auth.token = "tok_ABC123"',
    'transport.tls.enable = true',
    'log.to = "console"',
    'log.level = "info"',
    '[[proxies]]',
    'name = "dsh-frp-home-9f3c1a2b"',
    'type = "http"',
    'localIP = "127.0.0.1"',
    'localPort = 3081',
    'subdomain = "home-9f3c1a2b"',
  ];
  for (const line of must) assert.ok(toml.includes(line), `missing: ${line}\n---\n${toml}`);
  assert.ok(!toml.includes('remotePort'), 'subdomain 模式不应出现 remotePort');
});

test('frpc.toml（remotePort 模式）：写 remotePort、不写 subdomain', () => {
  const toml = buildFrpcToml(baseCfg({ mode: 'remotePort', remotePort: 26081, transport: 'tcp' }));
  assert.ok(toml.includes('remotePort = 26081'), toml);
  assert.ok(!toml.includes('subdomain'), toml);
  assert.ok(toml.includes('transport.tls.enable = false'), toml);
});

test('frpc.toml（customDomains 模式）：写 customDomains、不写 subdomain/remotePort', () => {
  const toml = buildFrpcToml(
    baseCfg({ mode: 'customDomains', customDomains: ['home.dsh.example.com', 'dsh.example.com'] }),
  );
  assert.ok(
    toml.includes('customDomains = ["home.dsh.example.com", "dsh.example.com"]'),
    toml,
  );
  assert.ok(!toml.includes('subdomain ='), toml);
  assert.ok(!toml.includes('remotePort'), toml);
});

test('frpc.toml：token 含引号/反斜杠时仍生成合法 TOML 字符串', () => {
  const toml = buildFrpcToml(baseCfg({ authToken: 'a"b\\c' }));
  assert.ok(toml.includes('auth.token = "a\\"b\\\\c"'), toml);
});

test('frpc.toml：拨 VPN 保活四键（loginFailExit / dialServerTimeout / heartbeat / dnsServer）', () => {
  const toml = buildFrpcToml(
    baseCfg({ dnsServer: '223.5.5.5', dialServerTimeout: 4, heartbeatInterval: 8, heartbeatTimeout: 20 }),
  );
  assert.ok(toml.includes('loginFailExit = false'), `登录失败必须退化成无限重试：\n${toml}`);
  assert.ok(toml.includes('dnsServer = "223.5.5.5"'), toml);
  assert.ok(toml.includes('transport.dialServerTimeout = 4'), toml);
  assert.ok(toml.includes('transport.heartbeatInterval = 8'), toml);
  assert.ok(toml.includes('transport.heartbeatTimeout = 20'), toml);

  // 未填 DNS 时不写该键（frpc 回落系统 DNS），但保活键必须始终在
  const bare = buildFrpcToml(baseCfg({ dnsServer: '' }));
  assert.ok(!bare.includes('dnsServer'), bare);
  assert.ok(bare.includes('loginFailExit = false'), bare);
  assert.ok(bare.includes('transport.dialServerTimeout = 5'), bare);
});

test('restartDelayMs：3→6→12→24→48→60s 封顶，永不放弃', () => {
  assert.equal(restartDelayMs(0), RESTART_BASE_MS);
  assert.deepEqual(
    [0, 1, 2, 3, 4, 5, 6, 50].map((r) => restartDelayMs(r) / 1000),
    [3, 6, 12, 24, 48, 60, 60, 60],
  );
  assert.equal(RESTART_MAX_MS, 60_000);
  // 负数 / 非数字按第 0 轮处理，不会算出 NaN 延迟去 setTimeout
  assert.equal(restartDelayMs(-3), RESTART_BASE_MS);
  assert.equal(restartDelayMs(Number.NaN), RESTART_BASE_MS);
});

test('tunnelEventOf：就绪行不被断线规则抢走，重连成功不算 down', () => {
  assert.equal(tunnelEventOf('2026-11-12 10:00:00.000 [I] [service.go:355] login to server success'), 'ready');
  assert.equal(tunnelEventOf('2026-11-12 10:00:00.120 [I] [control.go:174] start proxy success'), 'ready');
  assert.equal(tunnelEventOf('2026-11-12 10:00:01.000 [W] [service.go:237] connection to server closed'), 'down');
  assert.equal(
    tunnelEventOf('2026-11-12 10:00:02.000 [W] [service.go:265] try to reconnect to server...'),
    'down',
  );
  assert.equal(
    tunnelEventOf('2026-11-12 10:00:03.000 [E] [service.go:302] connect to server error: dial tcp: i/o timeout'),
    'down',
  );
  assert.equal(
    tunnelEventOf('2026-11-12 10:00:04.000 [I] [service.go:290] reconnect to server success'),
    null,
  );
  assert.equal(tunnelEventOf('2026-11-12 10:00:05.000 [I] [control.go:1] some unrelated line'), null);
});

test('findLastTunnelEvent：取最后一条事件，不是「曾经成功过」', () => {
  const file = join(PKG_ROOT, 'test', '.last-event.log');
  writeFileSync(
    file,
    [
      '2026-11-12 10:00:00.000 [I] [service.go:355] login to server success, get run id [aaaaaaaa]',
      '2026-11-12 10:00:01.000 [W] [service.go:237] connection to server closed',
    ].join('\n'),
  );
  try {
    const ev = findLastTunnelEvent(file, 0);
    assert.equal(ev?.kind, 'down');
    assert.match(ev.line, /connection to server closed/);
  } finally {
    rmSync(file, { force: true });
  }
});

test('resolveFrpc：frpcPath > 随包 frpc-<platform>-<arch>[.exe] > PATH', () => {
  const cfg = baseCfg();
  const exe = process.platform === 'win32' ? '.exe' : '';
  const shipped = join(PKG_ROOT, 'bin', `frpc-${process.platform}-${process.arch}${exe}`);

  // 1) 配置路径存在 → 直接用它，压过随包二进制
  const viaCfg = resolveFrpc({ ...cfg, frpcPath: process.execPath });
  assert.equal(viaCfg.source, 'config');
  assert.equal(viaCfg.path, process.execPath);

  // 2) 配置路径不存在 → 落到随包二进制；该平台没内置就继续回退（PATH 或 null），不能抛
  const viaPlugin = resolveFrpc({ ...cfg, frpcPath: join(PKG_ROOT, 'test', 'no-such-frpc.exe') });
  if (existsSync(shipped)) {
    assert.equal(viaPlugin.source, 'plugin');
    assert.equal(viaPlugin.path, shipped);
  } else {
    assert.ok(viaPlugin === null || ['plugin', 'path'].includes(viaPlugin.source));
  }
});

test('updateConfig 保存 frpcPath 后 loadConfig 仍能读回', () => {
  const next = updateConfig({ frpcPath: 'C:/tools/frpc.exe' });
  assert.equal(next.frpcPath, 'C:/tools/frpc.exe');
});

/* ================================================================== *
 * 生命周期回归（F1/F2/F3/F4）
 * 进程类用例用 `node -e` 假 frpc 脚本；真二进制集成用例在检测不到
 * frpc/frps 时 skip（e5 要求）。
 * ================================================================== */

const QUIET = { info() {}, warn() {}, error() {} };

/** 假 frpc：打两行真实格式的就绪日志，然后常驻。 */
const FAKE_FRPC = [
  "process.stdout.write('2026-11-12 10:00:00.000 [I] [client/service.go:355] [aaaaaaaa] login to server success, get run id [aaaaaaaa]\\n');",
  "setTimeout(() => process.stdout.write('2026-11-12 10:00:00.120 [I] [client/control.go:174] [aaaaaaaa] [dsh-frp-test] start proxy success\\n'), 60);",
  'setInterval(() => {}, 1000);',
].join('\n');

function cleanDataDir() {
  const p = paths();
  mkdirSync(p.dir, { recursive: true });
  for (const f of [p.state, p.frpcToml, frpcLogPath()]) {
    try {
      rmSync(f, { force: true });
    } catch {
      /* ignore */
    }
  }
}

function cfgForFix(over = {}) {
  const cfg = loadConfig();
  return {
    ...cfg,
    hostId: 'fix-abcd1234',
    frpcPath: '',
    gateway: { ...cfg.gateway, port: 3091 },
    frp: {
      ...cfg.frp,
      enabled: true,
      serverAddr: '127.0.0.1',
      serverPort: 7122,
      authToken: 'FixToken123456',
      transport: 'tcp',
      mode: 'subdomain',
      subdomain: 'fix',
      ...over,
    },
  };
}

test('frpc.toml 重写：已有的宽松权限文件在启动时收紧为 0600（含隧道 token）', { skip: process.platform === 'win32' ? 'Windows 上 chmod 不改变 POSIX mode' : false }, () => {
  cleanDataDir();
  const p = paths();
  mkdirSync(p.dir, { recursive: true });
  writeFileSync(p.frpcToml, 'stale = true\n');
  chmodSync(p.frpcToml, 0o644);
  assert.equal(statSync(p.frpcToml).mode & 0o777, 0o644, '前置条件：旧文件是宽松权限');

  const m = createFrpcManager({
    getConfig: () => cfgForFix(),
    log: QUIET,
    spawnOverride: { command: process.execPath, args: ['-e', FAKE_FRPC] },
  });
  const r = m.start();
  try {
    assert.equal(r.ok, true, JSON.stringify(r));
    assert.equal(statSync(p.frpcToml).mode & 0o777, 0o600, '启动重写后应收紧到 0600');
    const toml = readFileSync(p.frpcToml, 'utf8');
    assert.match(toml, /FixToken123456/, '重写后仍是当前配置生成的 TOML');
    assert.doesNotMatch(toml, /stale = true/);
  } finally {
    m.stop();
  }
});

async function waitFor(fn, timeoutMs = 8000, stepMs = 80) {
  const end = Date.now() + timeoutMs;
  let last;
  while (Date.now() < end) {
    last = await fn();
    if (last) return last;
    await new Promise((r) => setTimeout(r, stepMs));
  }
  return last;
}

test('F2/F3：假 frpc 打出 start proxy success → state=running 且持久化，日志落盘', async () => {
  cleanDataDir();
  const cfg = cfgForFix();
  const m = createFrpcManager({
    getConfig: () => cfg,
    log: QUIET,
    spawnOverride: { command: process.execPath, args: ['-e', FAKE_FRPC] },
  });
  const r = m.start();
  assert.equal(r.ok, true, JSON.stringify(r));
  assert.ok(r.pid > 0);

  const st = await waitFor(() => (m.status().state === 'running' ? m.status() : null), 6000);
  assert.ok(st, `未进入 running：${JSON.stringify(m.status())}`);
  assert.equal(st.state, 'running');
  assert.equal(st.pid, r.pid);
  assert.equal(st.logPath, frpcLogPath());

  // 持久化：不是只在内存里 running
  const persisted = readState();
  assert.equal(persisted.frpState, 'running');
  assert.equal(persisted.pid, r.pid);

  // F3：frpc 自己的输出落盘
  const logText = readFileSync(frpcLogPath(), 'utf8');
  assert.match(logText, /start proxy success|login to server success/);

  m.stop();
  assert.equal(readState().frpState, 'stopped');
});

/** 假 frpc：先 login success，再报断线，然后常驻（模拟拨 VPN 后链路被切断）。 */
const FAKE_FRPC_DOWN = [
  "process.stdout.write('2026-11-12 10:00:00.000 [I] [client/service.go:355] [aaaaaaaa] login to server success, get run id [aaaaaaaa]\\n');",
  "setTimeout(() => process.stdout.write('2026-11-12 10:00:02.000 [W] [client/service.go:237] [aaaaaaaa] connection to server closed\\n'), 400);",
  'setInterval(() => {}, 1000);',
].join('\n');

test('F6：进程活着但链路断了 → reconnecting（不是 running，也不是 stopped）', async () => {
  cleanDataDir();
  const cfg = cfgForFix();
  const m = createFrpcManager({
    getConfig: () => cfg,
    log: QUIET,
    spawnOverride: { command: process.execPath, args: ['-e', FAKE_FRPC_DOWN] },
  });
  const r = m.start();
  assert.equal(r.ok, true, JSON.stringify(r));

  const up = await waitFor(() => (m.status().state === 'running' ? m.status() : null), 6000);
  assert.ok(up, `未先进入 running：${JSON.stringify(m.status())}`);

  const down = await waitFor(() => (m.status().state === 'reconnecting' ? m.status() : null), 6000);
  assert.ok(down, `断线后没有进 reconnecting：${JSON.stringify(m.status())}`);
  assert.equal(down.pid, r.pid, '进程还活着，pid 不该被清掉');
  assert.match(down.lastError ?? '', /connection to server closed/);
  assert.equal(readState().frpState, 'reconnecting', 'reconnecting 必须能落盘（不被枚举降级）');
  assert.equal(isProcessAlive(r.pid), true);

  m.stop();
  assert.equal(m.status().state, 'stopped');
});

test('F5：假 frpc 秒退时进 starting + 排下一轮重启，绝不打 frpc_restart_limit', async () => {
  cleanDataDir();
  const cfg = cfgForFix();
  const warns = [];
  const m = createFrpcManager({
    getConfig: () => cfg,
    log: { info() {}, warn: (s) => warns.push(String(s)), error: (s) => warns.push(String(s)) },
    // 立刻退出：模拟拨 VPN 抢走路由后 frpc 秒失败
    spawnOverride: { command: process.execPath, args: ['-e', 'process.exit(1)'] },
  });
  const r = m.start();
  assert.equal(r.ok, true, JSON.stringify(r));

  // 先等「进程真的退过一次」（lastError 记下 frpc_exited），再断言退避
  const st = await waitFor(() => {
    const s = m.status();
    return s.state === 'starting' && /frpc_exited/.test(s.lastError ?? '') ? s : null;
  }, 6000);
  assert.ok(st, `退出后应停在 starting 等重试：${JSON.stringify(m.status())}`);
  assert.notEqual(st.lastError, 'frpc_restart_limit');
  assert.ok(
    warns.some((w) => /3s 后重启（第 1 轮/.test(w)),
    `没有按退避排重启：${warns.join(' | ')}`,
  );
  m.stop(); // 清掉待触发的重启定时器
});

test('F1：父进程退出后 frpc 仍存活（detached + 日志 fd，不是管道）', async () => {
  cleanDataDir();
  const homeDir = process.env.DSH_HOME;
  const script = join(homeDir, 'spawn-and-exit.mjs');
  const mod = pathToFileURL(join(PKG_ROOT, 'lib', 'frpc.mjs')).href;
  const cfgMod = pathToFileURL(join(PKG_ROOT, 'lib', 'config.mjs')).href;
  writeFileSync(
    script,
    [
      `import { createFrpcManager } from ${JSON.stringify(mod)};`,
      `import { loadConfig } from ${JSON.stringify(cfgMod)};`,
      'const cfg = loadConfig();',
      "cfg.frp = { ...cfg.frp, enabled: true, serverAddr: '127.0.0.1', serverPort: 7122, authToken: 't', mode: 'subdomain', subdomain: 'fix' };",
      `const fake = ${JSON.stringify(FAKE_FRPC)};`,
      'const m = createFrpcManager({ getConfig: () => cfg, log: { info() {}, warn() {}, error() {} }, spawnOverride: { command: process.execPath, args: ["-e", fake] } });',
      'const r = m.start();',
      'process.stdout.write(JSON.stringify(r));',
      'setTimeout(() => process.exit(0), 900);',
    ].join('\n'),
  );

  const out = execFileSync(process.execPath, [script], { encoding: 'utf8', env: { ...process.env } });
  const r = JSON.parse(out.trim());
  assert.equal(r.ok, true, out);
  assert.ok(r.pid > 0, out);

  await new Promise((res) => setTimeout(res, 2000)); // 父进程已退出
  assert.equal(isProcessAlive(r.pid), true, `父进程退出后 frpc pid=${r.pid} 已消失（F1 回归）`);
  assert.match(readFileSync(frpcLogPath(), 'utf8'), /start proxy success|login to server success/);

  // 收尾：清掉脱离的假 frpc
  try {
    if (process.platform === 'win32') execFileSync('taskkill', ['/PID', String(r.pid), '/T', '/F'], { stdio: 'ignore' });
    else process.kill(r.pid, 'SIGKILL');
  } catch {
    /* 已退出 */
  }
  rmSync(script, { force: true });
});

test('F4：state.json 里的 pid 已死 → status 报 stopped + lastError + pid:null', async () => {
  cleanDataDir();
  const cfg = cfgForFix();
  const m = createFrpcManager({ getConfig: () => cfg, log: QUIET });
  // 借一个真实但已退出的进程 pid（等待其回收）
  const p = spawn(process.execPath, ['-e', 'process.exit(0)'], { stdio: 'ignore' });
  const stalePid = p.pid;
  await new Promise((res) => p.on('exit', res));
  await new Promise((res) => setTimeout(res, 300));

  writeState({ frpState: 'running', frpSince: Date.now() - 5000, lastError: null, pid: stalePid });
  const st = m.status();
  assert.equal(st.state, 'stopped', `stale pid=${stalePid} 应判 stopped，实际 ${st.state}`);
  assert.equal(st.pid, null);
  assert.ok(st.lastError && st.lastError.length > 0, 'lastError 必须说明原因');
  assert.match(st.lastError, /frpc_exited|frpc_pid_missing/);
  // 并且写回：不再留着旧的 running+pid
  assert.equal(readState().frpState, 'stopped');
  assert.equal(readState().pid, null);
});

test('F3：frpc.log 超过 1 MiB 时截断保留尾部', () => {
  cleanDataDir();
  const file = frpcLogPath();
  const line = '2026-11-12 10:00:00.000 [I] [x] filler filler filler filler\n';
  const fd = openSync(file, 'w');
  try {
    const chunk = Buffer.from(line.repeat(200));
    let written = 0;
    while (written < LOG_MAX_BYTES + 300 * 1024) {
      writeSync(fd, chunk);
      written += chunk.length;
    }
    writeSync(fd, Buffer.from('2026-11-12 10:00:01.000 [I] [client/control.go:174] TAIL-MARK start proxy success\n'));
  } finally {
    closeSync(fd);
  }
  assert.ok(statSync(file).size > LOG_MAX_BYTES);
  const r = rotateLogFile(file);
  assert.equal(r.rotated, true);
  assert.ok(statSync(file).size <= LOG_KEEP_BYTES + 1024, `截断后 ${statSync(file).size} 应 ≤ ${LOG_KEEP_BYTES}`);
  const tail = readFileSync(file, 'utf8');
  assert.ok(tail.includes('TAIL-MARK'), '截断必须保留尾部（最新日志）');
  assert.ok(findReadyInLog(file, 0), '尾部仍有就绪行可被读到');
});

test('readLogLines：从文件尾部取最后 N 行（去 ANSI、去空行）', () => {
  cleanDataDir();
  const file = frpcLogPath();
  writeFileSync(
    file,
    [
      '\u001b[31m2026-11-20 10:00:00.000 [I] [a] line-1\u001b[0m',
      '',
      '2026-11-20 10:00:01.000 [I] [a] line-2',
      '2026-11-20 10:00:02.000 [I] [a] line-3',
    ].join('\n'),
  );
  assert.deepEqual(readLogLines(file, 2), [
    '2026-11-20 10:00:01.000 [I] [a] line-2',
    '2026-11-20 10:00:02.000 [I] [a] line-3',
  ]);
  const all = readLogLines(file, 10);
  assert.equal(all.length, 3, `空行不该算一行：${JSON.stringify(all)}`);
  assert.match(all[0], /^2026-11-20 10:00:00\.000/, 'ANSI 颜色码要去掉');
  assert.equal(LOG_PANEL_LINES, 20, '面板默认行数');
  assert.deepEqual(readLogLines(join(PKG_ROOT, 'test', '.no-such-frpc.log'), 5), [], '文件不存在给空数组');
});

test('clearLogs：截断日志文件、清空面板缓冲，隧道状态不变', async () => {
  cleanDataDir();
  const cfg = cfgForFix();
  const m = createFrpcManager({
    getConfig: () => cfg,
    log: QUIET,
    spawnOverride: { command: process.execPath, args: ['-e', FAKE_FRPC] },
  });
  m.start();
  try {
    const up = await waitFor(() => (m.status().state === 'running' ? m.status() : null), 6000);
    assert.ok(up, `假 frpc 应先就绪：${JSON.stringify(m.status())}`);
    assert.ok(m.status().logs.length > 0, '清之前应当有日志');
    assert.ok(statSync(frpcLogPath()).size > 0, '清之前日志文件应当有内容');

    const r = m.clearLogs();
    assert.equal(r.ok, true, JSON.stringify(r));
    assert.equal(r.truncated, true, '文件存在就应当被截断');
    assert.equal(statSync(frpcLogPath()).size, 0, '日志文件应变成 0 字节');
    assert.deepEqual(m.status().logs, [], '面板缓冲也要清空');
    assert.equal(m.status().state, 'running', '清日志不能动隧道状态');
    assert.ok(m.status().pid > 0, '进程还在，不该被顺带停掉');

    // 文件本来就不存在时不该报错
    rmSync(frpcLogPath(), { force: true });
    const r2 = m.clearLogs();
    assert.equal(r2.ok, true, JSON.stringify(r2));
    assert.equal(r2.truncated, false, '文件不存在不算截断');
  } finally {
    m.stop();
  }
});

test('start：state.json 没记 pid、进程表里有同 toml 的 frpc → 接管而不是再起一个', async () => {
  cleanDataDir();
  const cfg = cfgForFix();
  // 模拟「DSH 重启后 state.json 里没有 pid，但 frpc 还在跑」的孤儿进程
  const orphan = spawn(process.execPath, ['-e', FAKE_FRPC], { stdio: ['ignore', 'pipe', 'pipe'] });
  try {
    writeState({ frpState: 'stopped', frpSince: Date.now(), lastError: null, pid: null });

    const m = createFrpcManager({
      getConfig: () => cfg,
      log: QUIET,
      spawnOverride: { command: process.execPath, args: ['-e', FAKE_FRPC] },
      findPidsOverride: () => [orphan.pid],
    });
    const r = m.start();
    assert.equal(r.ok, true, JSON.stringify(r));
    assert.equal(r.adopted, true, '应当走进程表接管分支，而不是 spawn 新进程');
    assert.equal(r.pid, orphan.pid, `接管的应当是进程表里那个 pid：${JSON.stringify(r)}`);

    // 关键：没有起第二个 frpc（第二个只会一直 "proxy already exists"）
    const st = m.status();
    assert.equal(st.pid, orphan.pid, 'state.json 要补齐孤儿 pid');
    assert.ok(['starting', 'running'].includes(st.state), `接管后状态应可推进：${JSON.stringify(st)}`);
    m.stop();
  } finally {
    try {
      orphan.kill('SIGKILL');
    } catch {
      /* 已退出 */
    }
  }
});

test('接管：state.json 的 pid 还活着 → status().logs 读日志文件兜底（不再「暂无日志」）', async () => {
  cleanDataDir();
  const cfg = cfgForFix();
  const m1 = createFrpcManager({
    getConfig: () => cfg,
    log: QUIET,
    spawnOverride: { command: process.execPath, args: ['-e', FAKE_FRPC] },
  });
  const r = m1.start();
  assert.equal(r.ok, true, JSON.stringify(r));
  const up = await waitFor(() => (m1.status().state === 'running' ? m1.status() : null), 6000);
  assert.ok(up, `假 frpc 应先就绪：${JSON.stringify(m1.status())}`);

  // 模拟「插件进程重启」：新管理器没有内存日志缓冲，只能靠 state.json + frpc.log
  const m2 = createFrpcManager({ getConfig: () => cfg, log: QUIET });
  try {
    const st = m2.status();
    assert.equal(st.state, 'running', JSON.stringify(st));
    assert.equal(st.pid, r.pid);
    assert.ok(st.logs.length > 0, `接管后 logs 不能为空：${JSON.stringify(st)}`);
    assert.ok(
      st.logs.some((l) => /start proxy success|login to server success/.test(l)),
      `logs 应包含文件里的就绪行：${JSON.stringify(st.logs)}`,
    );
    assert.ok(
      st.logs.length <= LOG_PANEL_LINES,
      `status().logs 最多 ${LOG_PANEL_LINES} 行，实际 ${st.logs.length}`,
    );
  } finally {
    m2.stop();
    m1.stop();
  }
});

test('F2：就绪行解析（登录/代理两种信号 + 时间戳过滤）', () => {
  cleanDataDir();
  const file = frpcLogPath();
  writeFileSync(file, [
    '2026-11-12 09:00:00.000 [I] [client/service.go:355] [old] login to server success, get run id [old]',
    '2026-11-12 10:00:00.000 [I] [sub/root.go:194] start frpc service',
  ].join('\n'));
  assert.ok(findReadyInLog(file, 0), '无 since 时应命中历史就绪行');
  const since = Date.parse('2026-11-12T09:30:00');
  assert.equal(findReadyInLog(file, since), null, '早于本次启动的就绪行不算（避免误判 running）');
});

/* ---------------- 真 frpc/frps 集成用例（e5 要求） ---------------- */

function findOnPathTool(name) {
  const dirs = String(process.env.PATH ?? '').split(delimiter).filter(Boolean);
  const names = process.platform === 'win32' ? [`${name}.exe`, name] : [name];
  for (const dir of dirs) for (const n of names) {
    const full = join(dir, n);
    if (existsSync(full)) return full;
  }
  return null;
}

function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.on('error', reject);
    s.listen(0, '127.0.0.1', () => {
      const p = s.address().port;
      s.close(() => resolve(p));
    });
  });
}

function waitPort(port, timeoutMs = 8000) {
  const end = Date.now() + timeoutMs;
  return new Promise((resolve) => {
    const tick = () => {
      const sock = net.connect({ host: '127.0.0.1', port });
      sock.once('connect', () => {
        sock.destroy();
        resolve(true);
      });
      sock.once('error', () => {
        sock.destroy();
        if (Date.now() > end) resolve(false);
        else setTimeout(tick, 120);
      });
    };
    tick();
  });
}

const FRPC_PATH = findOnPathTool('frpc');
const FRPS_PATH = findOnPathTool('frps');

test(
  '集成：真 frpc 起隧道 → ready 落盘 → status running → 杀掉后 stopped',
  { skip: !FRPC_PATH || !FRPS_PATH ? '未检测到 frpc/frps 二进制，跳过真二进制集成用例' : false },
  async () => {
    const bindPort = await freePort();
    const vhostPort = await freePort();
    const localPort = await freePort();
    const token = 'FixToken123456';
    const subdomain = 'fix';

    // 本地被隧道指向的上游（模拟 DSH）
    const upstream = http.createServer((req, res) => {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ ok: true, from: 'tunnel-test', path: req.url }));
    });
    await new Promise((r) => upstream.listen(localPort, '127.0.0.1', r));

    const work = join(process.env.DSH_HOME, 'e2e');
    mkdirSync(work, { recursive: true });
    const frpsToml = join(work, 'frps.toml');
    writeFileSync(
      frpsToml,
      [
        'bindAddr = "127.0.0.1"',
        `bindPort = ${bindPort}`,
        `vhostHTTPPort = ${vhostPort}`,
        'subDomainHost = "fix.test"',
        'transport.tls.force = false',
        'auth.method = "token"',
        `auth.token = "${token}"`,
        'log.to = "console"',
        'log.level = "info"',
        'log.disablePrintColor = true',
      ].join('\n') + '\n',
    );

    const frpsOut = join(work, 'frps.log');
    const outFd = openSync(frpsOut, 'w');
    const frps = spawn(FRPS_PATH, ['-c', frpsToml], { stdio: ['ignore', outFd, outFd], windowsHide: true });
    closeSync(outFd);
    try {
      assert.equal(await waitPort(bindPort), true, `frps 未在 bindPort ${bindPort} 上监听`);

      const configPath = join(work, 'config.json');
      const cfg = cfgForFix({ serverPort: bindPort, subdomain, publicUrl: `http://fix.fix.test:${vhostPort}` });
      const full = { ...cfg, gateway: { ...cfg.gateway, port: localPort } };
      writeFileSync(configPath, `${JSON.stringify(full, null, 2)}\n`);

      const cli = join(PKG_ROOT, 'bin', 'dsh-frp-pocket.mjs');
      const env = { ...process.env };
      const runCli = (args) =>
        execFileSync(process.execPath, [cli, 'frpc', ...args, '--config', configPath], {
          encoding: 'utf8',
          env,
          timeout: 30000,
        });

      // 1) start：CLI 打印后退出，frpc 必须独立存活并进入 running
      const started = JSON.parse(runCli(['start']).trim());
      assert.equal(started.result.ok, true, JSON.stringify(started));
      const pid = started.status.pid;
      assert.ok(pid > 0);
      assert.equal(started.status.state, 'running', `start 后应 running：${JSON.stringify(started)}`);
      assert.equal(readState().frpState, 'running');

      // 2) CLI 已退出，frpc 仍在（F1）
      await new Promise((r) => setTimeout(r, 2500));
      assert.equal(isProcessAlive(pid), true, 'CLI 退出后 frpc 必须仍存活');
      const frpsLog = readFileSync(frpsOut, 'utf8');
      assert.match(frpsLog, /new proxy .* success/);
      assert.ok(!/client exit success/.test(frpsLog), 'frps 不应记录 client exit success');

      // 3) 隧道真的通（vhost + subdomain）
      const body = await new Promise((resolve, reject) => {
        const req = http.request(
          {
            host: '127.0.0.1',
            port: vhostPort,
            path: '/frp-pocket/api/info',
            headers: { Host: `${subdomain}.fix.test` },
          },
          (res) => {
            let b = '';
            res.on('data', (d) => (b += d));
            res.on('end', () => resolve({ status: res.statusCode, body: b }));
          },
        );
        req.on('error', reject);
        req.end();
      });
      assert.equal(body.status, 200);
      assert.match(body.body, /tunnel-test/);

      // 4) status 探活：活着 → running + 日志路径
      const alive = JSON.parse(runCli(['status']).trim());
      assert.equal(alive.frpState, 'running', JSON.stringify(alive));
      assert.equal(alive.pid, pid);
      assert.equal(alive.logPath, frpcLogPath());
      assert.match(readFileSync(frpcLogPath(), 'utf8'), /start proxy success|login to server success/);

      // 5) 外部杀掉 frpc → ≤5s status 报 stopped + lastError + pid:null（F4）
      if (process.platform === 'win32') {
        execFileSync('taskkill', ['/PID', String(pid), '/T', '/F'], { stdio: 'ignore' });
      } else {
        process.kill(pid, 'SIGKILL');
      }
      const after = await waitFor(
        () => {
          const j = JSON.parse(runCli(['status']).trim());
          return j.frpState === 'stopped' ? j : null;
        },
        5000,
        400,
      );
      assert.ok(after, '杀进程后 status 必须报 stopped');
      assert.equal(after.pid, null);
      assert.ok(after.lastError, 'lastError 必须说明原因');
    } finally {
      try {
        upstream.close();
      } catch {
        /* ignore */
      }
      try {
        frps.kill();
      } catch {
        /* ignore */
      }
    }
  },
);

// ---------- 域名冲突自愈（frps 说 router config conflict 时重掷域名） ----------

// 注意：不能在这里写 "\n" 转义 —— 它会被外层写成真换行，塞进 node -e 的脚本里就断句了。
const NL = String.fromCharCode(10);
const FAKE_FRPC_CONFLICT = [
  "process.stdout.write('[W] [client/control.go:172] [c1] [p1] start error: router config conflict' + String.fromCharCode(10));",
  'setInterval(() => {}, 1000);',
].join(String.fromCharCode(10));

test('CONFLICT_PATTERN：认 frps 的 router config conflict，不误伤正常行', () => {
  const hit = [
    '[W] [client/control.go:172] [c1] [p1] start error: router config conflict',
    '[W] [client/control.go:172] [c1] [p1] start proxy error: router config conflict',
    'custom domain panel.chenz.vip already registered',
  ];
  for (const line of hit) assert.ok(CONFLICT_PATTERN.test(line), `该认出来: ${line}`);

  const miss = [
    '[I] [client/control.go:172] [c1] [p1] start proxy success',
    '[I] [client/service.go:196] try to connect to server...',
    '[I] [client/control.go:172] [c1] [p1] start error: port already used',
    '[W] connection to server closed',
  ];
  for (const line of miss) assert.ok(!CONFLICT_PATTERN.test(line), `不该认出来: ${line}`);
});

test('域名冲突：自动重掷一个新域名并写回配置', async () => {
  const before = updateConfig({
    frp: {
      enabled: true,
      serverAddr: 'home.dsh.example.com',
      serverPort: 7000,
      authToken: 'tok',
      transport: 'tls',
      mode: 'customDomains',
      domainSuffix: 'dsh.example.com',
      autoDomain: true,
      customDomains: ['abcdefgh.dsh.example.com'],
      publicUrl: 'https://abcdefgh.dsh.example.com',
    },
  });
  assert.equal(before.frp.customDomains[0], 'abcdefgh.dsh.example.com');

  const manager = createFrpcManager({
    getConfig: () => loadConfig(),
    log: { info() {}, warn() {}, error() {} },
    spawnOverride: { command: process.execPath, args: ['-e', FAKE_FRPC_CONFLICT] },
  });

  try {
    const started = manager.start();
    assert.equal(started.ok, true);

    // 250ms 一次 tail + 500ms 才重启，给足 3 秒
    const deadline = Date.now() + 3000;
    let host = '';
    while (Date.now() < deadline) {
      host = loadConfig().frp.customDomains[0] ?? '';
      if (host && host !== 'abcdefgh.dsh.example.com') break;
      await new Promise((r) => setTimeout(r, 100));
    }

    assert.notEqual(host, 'abcdefgh.dsh.example.com', '旧域名应该被换掉');
    assert.match(host, /^[a-z2-9]{8}\.dsh\.example\.com$/, `新域名格式不对: ${host}`);
    assert.equal(loadConfig().frp.publicUrl, `https://${host}`, 'publicUrl 要跟着换');
    assert.equal(loadConfig().frp.autoDomain, true, 'autoDomain 保持不变');

    const logText = manager.logTail(50).join('\n');
    assert.match(logText, /域名冲突/, '日志要说清楚发生了什么');
    assert.match(logText, /重掷为/, '日志要给出新域名');
    assert.match(logText, /第 1\/3 次/, '日志要带上重掷次数');
  } finally {
    manager.stop();
  }
});

test('域名冲突：手填域名不自动换，只报 domain_conflict', async () => {
  updateConfig({
    frp: {
      enabled: true,
      serverAddr: 'home.dsh.example.com',
      serverPort: 7000,
      authToken: 'tok',
      transport: 'tls',
      mode: 'customDomains',
      domainSuffix: 'dsh.example.com',
      autoDomain: false,
      customDomains: ['mine.dsh.example.com'],
      publicUrl: 'https://mine.dsh.example.com',
    },
  });

  const manager = createFrpcManager({
    getConfig: () => loadConfig(),
    log: { info() {}, warn() {}, error() {} },
    spawnOverride: { command: process.execPath, args: ['-e', FAKE_FRPC_CONFLICT] },
  });

  try {
    manager.start();
    const deadline = Date.now() + 3000;
    let logText = '';
    while (Date.now() < deadline) {
      logText = manager.logTail(50).join('\n');
      if (/不自动更换/.test(logText)) break;
      await new Promise((r) => setTimeout(r, 100));
    }
    assert.match(logText, /不自动更换/);
    assert.equal(loadConfig().frp.customDomains[0], 'mine.dsh.example.com', '手填域名不能被改');
  } finally {
    manager.stop();
  }
});
