// rc.4 上游认证适配：provider 注册、secret 校验、头覆盖与旧版回退
import { test } from 'node:test';
import assert from 'node:assert/strict';

import {
  GATEWAY_AUTH_HEADER,
  applyUpstreamAuth,
  installUpstreamAuth,
  readLaunchToken,
} from '../lib/upstream-auth.mjs';

function fakeCtx({ registerThrows = false } = {}) {
  const state = {
    providers: [],
    registeredPrincipal: null,
    unregisterCalls: 0,
    peerDisposeCalls: 0,
    aborted: false,
    controller: new AbortController(),
  };
  const peer = {
    signal: state.controller.signal,
    async dispose() {
      state.peerDisposeCalls += 1;
      state.controller.abort();
    },
  };
  const ctx = {
    connection: {
      authentication: {
        register(provider) {
          if (registerThrows) throw new Error('registry disposed');
          state.providers.push(provider);
          return async () => {
            state.unregisterCalls += 1;
          };
        },
      },
      createPeer(options) {
        state.registeredPrincipal = options.principal;
        return peer;
      },
    },
  };
  return { ctx, state, peer };
}

test('installUpstreamAuth：注册 provider 并签发随机 secret，认对 header 返回 owner peer', () => {
  const { ctx, state, peer } = fakeCtx();
  const auth = installUpstreamAuth(ctx);
  assert.ok(auth, '应安装上游认证');
  assert.equal(auth.header, GATEWAY_AUTH_HEADER);
  assert.match(auth.value, /^[0-9a-f]{64}$/);
  assert.deepEqual(state.registeredPrincipal, { kind: 'owner' });
  assert.equal(state.providers.length, 1);

  const provider = state.providers[0];
  assert.equal(provider.authenticate({ headers: { [GATEWAY_AUTH_HEADER]: auth.value } }), peer);
  // node:http 键大小写不固定
  assert.equal(provider.authenticate({ headers: { 'X-DSH-Pocket-Gateway': auth.value } }), peer);
  // Fetch Headers 表示
  assert.equal(
    provider.authenticate({ headers: new Headers({ [GATEWAY_AUTH_HEADER]: auth.value }) }),
    peer,
  );
  // 错误 / 缺失 / 多值都不认
  assert.equal(provider.authenticate({ headers: { [GATEWAY_AUTH_HEADER]: 'wrong' } }), undefined);
  assert.equal(provider.authenticate({ headers: {} }), undefined);
  assert.equal(provider.authenticate({}), undefined);
  assert.equal(provider.authenticate({ headers: { [GATEWAY_AUTH_HEADER]: [auth.value] } }), undefined);
  // peer 失效后不再认
  state.aborted = true;
  state.controller.abort();
  assert.equal(provider.authenticate({ headers: { [GATEWAY_AUTH_HEADER]: auth.value } }), undefined);
});

test('installUpstreamAuth：dispose 幂等，注销 provider 并释放 peer', async () => {
  const { ctx, state } = fakeCtx();
  const auth = installUpstreamAuth(ctx);
  await auth.dispose();
  assert.equal(state.unregisterCalls, 1);
  assert.equal(state.peerDisposeCalls, 1);
  await auth.dispose();
  assert.equal(state.unregisterCalls, 1);
  assert.equal(state.peerDisposeCalls, 1);
});

test('installUpstreamAuth：旧版 DSH（没有 authentication）返回 null', () => {
  assert.equal(installUpstreamAuth({ connection: {} }), null);
  assert.equal(installUpstreamAuth({}), null);
  assert.equal(installUpstreamAuth(), null);
});

test('installUpstreamAuth：注册抛错时降级返回 null 并记 warn', () => {
  const { ctx } = fakeCtx({ registerThrows: true });
  const warnings = [];
  const auth = installUpstreamAuth(ctx, { log: { warn: (m) => warnings.push(m) } });
  assert.equal(auth, null);
  assert.equal(warnings.length, 1);
  assert.match(warnings[0], /上游认证注册失败/);
});

test('applyUpstreamAuth：覆盖客户端伪造的同名头并写入真实 secret', () => {
  const auth = { header: GATEWAY_AUTH_HEADER, value: 'real-secret' };
  const headers = {
    host: '127.0.0.1:1',
    [GATEWAY_AUTH_HEADER]: 'forged',
    'X-DSH-Pocket-Gateway': 'forged-again',
    cookie: 'a=b',
  };
  applyUpstreamAuth(headers, auth);
  assert.equal(headers[GATEWAY_AUTH_HEADER], 'real-secret');
  assert.equal(
    Object.keys(headers).filter((k) => k.toLowerCase() === GATEWAY_AUTH_HEADER).length,
    1,
    '同名头只应剩一个',
  );
  assert.equal(headers.cookie, 'a=b');
  // 旧版不传 auth：不写认证头，但客户端伪造的同名头也要剥掉
  const plain = { host: '127.0.0.1:1', [GATEWAY_AUTH_HEADER]: 'forged' };
  assert.equal(applyUpstreamAuth(plain, null), plain);
  assert.equal(plain[GATEWAY_AUTH_HEADER], undefined);
  assert.equal(plain.host, '127.0.0.1:1');
});

test('readLaunchToken：旧版走 authenticatedUrl，rc.4 无该方法返回空串', () => {
  assert.equal(
    readLaunchToken({ connection: { authenticatedUrl: () => 'http://127.0.0.1/?token=launch-abc' } }),
    'launch-abc',
  );
  assert.equal(readLaunchToken({ connection: {} }), '');
  assert.equal(
    readLaunchToken({
      connection: {
        authenticatedUrl: () => {
          throw new Error('gone');
        },
      },
    }),
    '',
  );
  assert.equal(readLaunchToken(), '');
});
