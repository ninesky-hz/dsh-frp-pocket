// 插件启动生命周期：rc.1/rc.2（同为 Cordis 4.3）fiber.signal 打断启动、旧版 disposer 兜底、正常启动不被影响
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createServer } from 'node:net';

import { apply } from '../lib/index.js';
import { writeConfig } from '../lib/config.mjs';

function freePort() {
  return new Promise((resolve, reject) => {
    const srv = createServer();
    srv.once('error', reject);
    srv.listen(0, '127.0.0.1', () => {
      const { port } = srv.address();
      srv.close(() => resolve(port));
    });
  });
}

function fakeHostCtx({ signal, task = false } = {}) {
  const effects = [];
  const state = { rpcHandles: 0, rpcDisposed: 0, logs: [], tasks: [], webServer: { port: 0 } };
  const record = (level) => (arg) => {
    state.logs.push(`${level}: ${arg instanceof Error ? arg.message : String(arg)}`);
  };
  const ctx = {
    webServer: state.webServer,
    connection: {
      rpc: {
        handle() {
          state.rpcHandles += 1;
          return () => {
            state.rpcDisposed += 1;
          };
        },
      },
    },
    logger: { info: record('info'), warn: record('warn'), error: record('error') },
    inject() {
      return { dispose() {} };
    },
    effect(fn) {
      const dispose = fn();
      if (typeof dispose === 'function') effects.push(dispose);
      return () => {};
    },
  };
  if (signal) ctx.fiber = { signal };
  if (task) {
    ctx.fiber.task = (fn) => {
      const running = Promise.resolve(fn());
      state.tasks.push(running);
      return running;
    };
  }
  return {
    ctx,
    state,
    // 模拟卸载：触发 effect disposer，并等待它们返回的 Promise（Cordis 4.2.1 与 4.3 都会 await）
    async unmount() {
      const list = effects.splice(0);
      await Promise.all(list.map((dispose) => Promise.resolve().then(() => dispose())));
    },
  };
}

async function waitFor(check, { timeoutMs = 8000, intervalMs = 15 } = {}) {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    if (check()) return;
    if (Date.now() >= deadline) throw new Error('waitFor timeout');
    await new Promise((r) => setTimeout(r, intervalMs));
  }
}

async function withTempHome(fn) {
  const home = mkdtempSync(join(tmpdir(), 'frp-pocket-lifecycle-'));
  const prev = process.env.DSH_HOME;
  process.env.DSH_HOME = home;
  try {
    return await fn(home);
  } finally {
    if (prev === undefined) delete process.env.DSH_HOME;
    else process.env.DSH_HOME = prev;
    rmSync(home, { recursive: true, force: true });
  }
}

test('apply：rc.1/rc.2 卸载先 abort fiber.signal，端口等待立即取消，不起网关/RPC', { timeout: 10000 }, async (t) => {
  // 用假时钟做确定性验证：abort 之后不推进任何计时器，启动也必须已经收完
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'], now: 0 });
  await withTempHome(async () => {
    const controller = new AbortController();
    const host = fakeHostCtx({ signal: controller.signal, task: true });
    assert.equal(apply(host.ctx, { dshVersion: '0.4.0-rc.1' }), undefined, 'apply 应同步返回，启动放进 fiber.task');
    assert.equal(host.state.tasks.length, 1, 'rc.1 应把启动流程登记为 fiber.task');
    t.mock.timers.tick(30); // 只让测试自己的 30ms 延时到期；端口等待的 200ms 计时器仍未触发
    await new Promise((resolve) => setImmediate(resolve));
    // rc.1 Cordis 卸载：先 abort fiber.signal，随后跑 effect disposer
    controller.abort();
    await host.unmount();
    assert.equal(host.state.rpcHandles, 0, '取消后不应注册 RPC');
    assert.equal(host.state.rpcDisposed, 0);
    assert.ok(host.state.logs.some((l) => l.includes('startup cancelled')), '日志应记录启动已取消');
  });
});

test('apply：旧版无 fiber.signal 时，卸载 effect disposer 置位也能打断端口等待', { timeout: 10000 }, async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'], now: 0 });
  await withTempHome(async () => {
    const host = fakeHostCtx();
    assert.equal(host.ctx.fiber, undefined);
    apply(host.ctx, { dshVersion: '0.3.0-rc.5' });
    t.mock.timers.tick(30);
    await new Promise((resolve) => setImmediate(resolve));
    const unmounting = host.unmount();
    // 旧版没有 signal：disposer 置 unloaded 后，最多再等当前这一轮 200ms 轮询计时器
    await new Promise((resolve) => setImmediate(resolve));
    t.mock.timers.tick(250);
    await unmounting;
    assert.equal(host.state.rpcHandles, 0);
    assert.ok(host.state.logs.some((l) => l.includes('startup cancelled')));
  });
});

test('apply：rc.2 端口就绪后正常启动网关并注册 RPC，卸载时全部收尾', async () => {
  await withTempHome(async () => {
    const gatewayPort = await freePort();
    writeConfig({ gateway: { port: gatewayPort, bind: '127.0.0.1' }, frp: { enabled: false } });
    const host = fakeHostCtx();
    apply(host.ctx, { dshVersion: '0.4.0-rc.2' });
    await new Promise((r) => setTimeout(r, 40));
    host.state.webServer.port = 9; // 假上游端口：只用于让网关开始监听，不发请求
    await waitFor(() => host.state.rpcHandles === 1);
    assert.equal(host.state.rpcHandles, 1, '应注册一次 RPC');
    assert.ok(host.state.logs.some((l) => l.includes(`网关已监听 127.0.0.1:${gatewayPort}`)));
    await host.unmount();
    assert.equal(host.state.rpcDisposed, 1, '卸载应撤销 RPC');
  });
});
