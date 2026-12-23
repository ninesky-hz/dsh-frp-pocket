// 启动前域名预检：已保存的自动域名不能在重启时被当成“别人占用”而换掉
import test from 'node:test';
import assert from 'node:assert/strict';

import { preflightDomain } from '../lib/index.js';

function makeLog() {
  const lines = [];
  return {
    lines,
    info: (line) => lines.push(line),
    warn: (line) => lines.push(line),
    error: (line) => lines.push(line),
  };
}

function config(overrides = {}) {
  return {
    frp: {
      checkUrl: 'https://panel.example.com',
      customDomains: ['keep.dsh.example.com'],
      domainSuffix: 'dsh.example.com',
      autoDomain: true,
      ...overrides,
    },
  };
}

test('已保存的自动域名重启时被面板判占用：不换域名', async () => {
  let picked = 0;
  let persisted = 0;
  const log = makeLog();
  const result = await preflightDomain(() => config(), log, {
    fresh: false,
    check: async () => ({ ok: true, taken: true, free: false }),
    pick: async () => {
      picked += 1;
      return { domain: 'fresh.dsh.example.com', checked: [] };
    },
    persist: () => {
      persisted += 1;
      return config();
    },
  });

  assert.equal(result, null);
  assert.equal(picked, 0);
  assert.equal(persisted, 0);
  assert.match(log.lines.join('\n'), /跳过启动前自动更换/);
});

test('首次生成域名时面板判占用：仍然换一个', async () => {
  let saved = null;
  const result = await preflightDomain(() => config(), makeLog(), {
    fresh: true,
    check: async () => ({ ok: true, taken: true, free: false }),
    pick: async () => ({ domain: 'fresh.dsh.example.com', checked: [] }),
    persist: (patch) => {
      saved = patch;
      return config({ ...patch.frp });
    },
  });

  assert.equal(result.changed, true);
  assert.equal(result.to, 'fresh.dsh.example.com');
  assert.deepEqual(saved.frp.customDomains, ['fresh.dsh.example.com']);
});

test('手填域名被占用：只告警，不自动换', async () => {
  let picked = 0;
  let persisted = 0;
  const result = await preflightDomain(() => config({ autoDomain: false, customDomains: ['mine.example.com'], domainSuffix: '' }), makeLog(), {
    fresh: true,
    check: async () => ({ ok: true, taken: true, free: false }),
    pick: async () => {
      picked += 1;
      return { domain: 'x.dsh.example.com' };
    },
    persist: () => {
      persisted += 1;
      return config();
    },
  });

  assert.equal(result.changed, false);
  assert.equal(result.error, 'domain_taken');
  assert.equal(picked, 0);
  assert.equal(persisted, 0);
});
