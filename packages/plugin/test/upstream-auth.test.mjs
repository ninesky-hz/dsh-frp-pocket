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
 * 模拟 Cordis 的服务栅栏：父上下文只 inject 了 connection，
 * 直接读 connection.authentication 会抛 "cannot get property ... without inject"；
 * 只有通过 ctx.inject([key], cb) 拿到的子上下文才能看到该服务。
 *
 * normalize=false 模拟 rc.4 / rc.5（Cordis 4.2，只认旧点号键 connection.authentication）；
 * normalize=true  模拟 rc.1/rc.2（同为 Cordis 4.3，点号键归一化成冒号键 connection:authentication，两个候选都会命中）。
 */
function fakeCtx({ registerThrows = false, available = true, manual = false, normalize = false } = {}) {
  const state = {
    providers: [],
    registeredPrincipal: null,
    createPeerCalls: 0,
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
  let pending = [];
  const connection = {
    createPeer(options) {
      state.createPeerCalls += 1;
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
  const run = (callback) => {
    // 子上下文：父 fiber 已 inject connection，本子上下文额外 inject 认证服务
    const sub = {
      connection: {
        createPeer: connection.createPeer,
        authentication,
      },
    };
    callback(sub);
  };
  const canonical = (key) => (normalize ? key.replaceAll('.', ':') : key);
  const target = normalize ? 'connection:authentication' : 'connection.authentication';
  const ctx = {
    connection,
    inject(deps, callback) {
      state.injectCalls.push(deps);
      // 旧版：服务永远不存在，回调不执行；不匹配当前运行时的键也一直 pending
      if (!available || deps.length !== 1 || canonical(deps[0]) !== target) return { dispose() {} };
      if (manual) {
        pending.push(() => run(callback));
        return { dispose() {} };
      }
      run(callback);
      return { dispose() {} };
    },
  };
  state.activate = () => {
    const fns = pending;
    pending = [];
    for (const fn of fns) fn();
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
  assert.deepEqual(state.injectCalls, [['connection:authentication'], ['connection.authentication']]);
  assert.equal(state.createPeerCalls, 1);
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

test('installUpstreamAuth：rc.1/rc.2（Cordis 4.3 冒号键归一化）两个候选命中同一服务，只注册一次', () => {
  const { ctx, state, peer } = fakeCtx({ normalize: true });
  const auth = installUpstreamAuth(ctx);
  assert.ok(auth);
  assert.equal(auth.ready, true);
  // 先冒号（新）后点号（旧兼容）；旧点号被 Cordis 归一化到同一服务，也会回调
  assert.deepEqual(state.injectCalls, [['connection:authentication'], ['connection.authentication']]);
  assert.equal(state.createPeerCalls, 1, '两个别名指向同一服务，只应建一次 Peer');
  assert.deepEqual(state.registeredPrincipal, { kind: 'owner' });
  assert.equal(state.providers.length, 1);
  const provider = state.providers[0];
  assert.equal(provider.authenticate({ headers: { [GATEWAY_AUTH_HEADER]: auth.value } }), peer);
  assert.equal(provider.authenticate({ headers: { [GATEWAY_AUTH_HEADER]: 'wrong' } }), undefined);
});

test('installUpstreamAuth：rc.1/rc.2 服务稍后才就绪，两个候选回调都到达也只注册一次', () => {
  const { ctx, state } = fakeCtx({ normalize: true, manual: true });
  const auth = installUpstreamAuth(ctx);
  assert.equal(auth.ready, false);
  assert.equal(state.createPeerCalls, 0);
  state.activate();
  assert.equal(auth.ready, true);
  assert.equal(state.createPeerCalls, 1);
  assert.equal(state.providers.length, 1);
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
  assert.deepEqual(state.injectCalls, [['connection:authentication'], ['connection.authentication']]);
  const headers = { host: '127.0.0.1:1', [GATEWAY_AUTH_HEADER]: 'forged' };
  applyUpstreamAuth(headers, auth);
  assert.equal(headers[GATEWAY_AUTH_HEADER], undefined);
  // 没有 ctx.inject 能力的上下文直接返回 null
  assert.equal(installUpstreamAuth({ connection: {} }), null);
  assert.equal(installUpstreamAuth({}), null);
  assert.equal(installUpstreamAuth(), null);
});

test('installUpstreamAuth：注册抛错时降级（ready=false）并记 warn，不拖垮插件', () => {
  for (const normalize of [false, true]) {
    const { ctx, state } = fakeCtx({ registerThrows: true, normalize });
    const warnings = [];
    const auth = installUpstreamAuth(ctx, { log: { warn: (m) => warnings.push(m) } });
    assert.ok(auth);
    assert.equal(auth.ready, false);
    assert.equal(state.providers.length, 0);
    assert.equal(state.createPeerCalls, 1, '注册失败也不再用另一个别名重试');
    assert.equal(warnings.length, 1);
    assert.match(warnings[0], /上游认证注册失败/);
  }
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
