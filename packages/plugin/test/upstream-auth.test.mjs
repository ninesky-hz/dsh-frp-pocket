// rc.4 上游认证适配：provider 注册、secret 校验、头覆盖与旧版回退
import { test } from 'node:test';
import assert from 'node:assert/strict';

import {
  GATEWAY_AUTH_HEADER,
  applyUpstreamAuth,
  installUpstreamAuth,
  readLaunchToken,
} from '../lib/upstream-auth.mjs';

/**
 * 模拟 Cordis 4.2 的服务栅栏：父上下文只 inject 了 connection，
 * 直接读 connection.authentication 会抛 "cannot get property ... without inject"；
 * 只有通过 ctx.inject(['connection.authentication'], cb) 拿到的子上下文才能看到该服务。
 */
function fakeCtx({ registerThrows = false, available = true, manual = false } = {}) {
  const state = {
    providers: [],
    registeredPrincipal: null,
    unregisterCalls: 0,
    peerDisposeCalls: 0,
    injectCalls: [],
    controller: new AbortController(),
  };
  const peer = {
    signal: state.controller.signal,
    async dispose() {
      state.peerDisposeCalls += 1;
      state.controller.abort();
    },
  };
  let pending = null;
  const connection = {
    createPeer(options) {
      state.registeredPrincipal = options.principal;
      return peer;
    },
  };
  Object.defineProperty(connection, 'authentication', {
    get() {
      throw new Error('cannot get property "connection.authentication" without inject');
    },
  });
  const authentication = {
    register(provider) {
      if (registerThrows) throw new Error('registry disposed');
      state.providers.push(provider);
      return async () => {
        state.unregisterCalls += 1;
        state.providers = state.providers.filter((p) => p !== provider);
      };
    },
  };
  const run = () => {
    // 子上下文：父 fiber 已 inject connection，本子上下文额外 inject connection.authentication
    const sub = {
      connection: {
        createPeer: connection.createPeer,
        authentication,
      },
    };
    run.callback(sub);
  };
  const ctx = {
    connection,
    inject(deps, callback) {
      state.injectCalls.push(deps);
      if (!available) return { dispose() {} }; // 旧版：服务永远不存在，回调不执行
      run.callback = callback;
      if (manual) {
        pending = run;
        return { dispose() {} };
      }
      run();
      return { dispose() {} };
    },
  };
  state.activate = () => {
    const fn = pending;
    pending = null;
    if (fn) fn();
  };
  return { ctx, state, peer };
}

test('installUpstreamAuth：通过 ctx.inject 子上下文注册 provider，父上下文不直接碰 connection.authentication', () => {
  const { ctx, state, peer } = fakeCtx();
  const auth = installUpstreamAuth(ctx);
  assert.ok(auth, '应安装上游认证');
  assert.equal(auth.header, GATEWAY_AUTH_HEADER);
  assert.match(auth.value, /^[0-9a-f]{64}$/);
  assert.equal(auth.ready, true);
  assert.deepEqual(state.injectCalls, [['connection.authentication']]);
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
  state.controller.abort();
  assert.equal(provider.authenticate({ headers: { [GATEWAY_AUTH_HEADER]: auth.value } }), undefined);
});

test('installUpstreamAuth：子上下文稍后才就绪，ready 之前不写认证头，就绪后再写', () => {
  const { ctx, state } = fakeCtx({ manual: true });
  const auth = installUpstreamAuth(ctx);
  assert.ok(auth);
  assert.equal(auth.ready, false);
  assert.equal(state.providers.length, 0);
  const headers = { host: '127.0.0.1:1', [GATEWAY_AUTH_HEADER]: 'forged' };
  applyUpstreamAuth(headers, auth);
  assert.equal(headers[GATEWAY_AUTH_HEADER], undefined, 'provider 未注册时不注入 secret');
  state.activate();
  assert.equal(auth.ready, true);
  assert.equal(state.providers.length, 1);
  applyUpstreamAuth(headers, auth);
  assert.equal(headers[GATEWAY_AUTH_HEADER], auth.value);
});

test('installUpstreamAuth：dispose 幂等，注销 provider 并释放 peer', async () => {
  const { ctx, state } = fakeCtx();
  const auth = installUpstreamAuth(ctx);
  await auth.dispose();
  assert.equal(state.unregisterCalls, 1);
  assert.equal(state.peerDisposeCalls, 1);
  assert.equal(auth.ready, false);
  assert.equal(state.providers.length, 0);
  await auth.dispose();
  assert.equal(state.unregisterCalls, 1);
  assert.equal(state.peerDisposeCalls, 1);
});

test('installUpstreamAuth：dispose 后子上下文才就绪，也不再注册 provider', async () => {
  const { ctx, state } = fakeCtx({ manual: true });
  const auth = installUpstreamAuth(ctx);
  await auth.dispose();
  state.activate();
  assert.equal(state.providers.length, 0);
  assert.equal(auth.ready, false);
  assert.equal(state.peerDisposeCalls, 0);
});

test('installUpstreamAuth：旧版 DSH（没有 connection.authentication 服务）不激活子上下文、不写认证头', () => {
  const { ctx, state } = fakeCtx({ available: false });
  const auth = installUpstreamAuth(ctx);
  assert.ok(auth, '旧版仍返回句柄，但保持未就绪');
  assert.equal(auth.ready, false);
  assert.equal(state.providers.length, 0);
  assert.equal(state.peerDisposeCalls, 0);
  assert.deepEqual(state.injectCalls, [['connection.authentication']]);
  const headers = { host: '127.0.0.1:1', [GATEWAY_AUTH_HEADER]: 'forged' };
  applyUpstreamAuth(headers, auth);
  assert.equal(headers[GATEWAY_AUTH_HEADER], undefined);
  // 没有 ctx.inject 能力的上下文直接返回 null
  assert.equal(installUpstreamAuth({ connection: {} }), null);
  assert.equal(installUpstreamAuth({}), null);
  assert.equal(installUpstreamAuth(), null);
});

test('installUpstreamAuth：注册抛错时降级（ready=false）并记 warn，不拖垮插件', () => {
  const { ctx, state } = fakeCtx({ registerThrows: true });
  const warnings = [];
  const auth = installUpstreamAuth(ctx, { log: { warn: (m) => warnings.push(m) } });
  assert.ok(auth);
  assert.equal(auth.ready, false);
  assert.equal(state.providers.length, 0);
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
