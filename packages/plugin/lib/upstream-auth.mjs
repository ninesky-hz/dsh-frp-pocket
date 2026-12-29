// DSH 上游认证适配：0.2.2 的 launch token 与 0.3.0-rc.4+ / 0.4.0-rc.1+ 的 authentication provider
//
// rc.4 起 Connection 不再暴露 authenticatedUrl / requestRejection：
//   - 首屏换 cookie 的 launch token 挪进了 @deepseek-ai/dsh-host-authentication-token；
//   - WebRoute 默认 auth=required，请求要先过 webserver/authorize →
//     connection.admit → connection:authentication 里注册的 provider。
// 所以插件自己签发一枚进程内随机 secret，只放在网关 → 127.0.0.1 上游的请求头里，
// 通过 connection:authentication.register 把它认成 owner Peer。
// 旧版 DSH 没有 authentication / createPeer 时保持未就绪，网关照旧走 launch token。
//
// 0.4.0-rc.1/rc.2（同为 Cordis 4.3）起关联服务键名用冒号：connection:authentication。
// 当前运行时对旧点号写法静默归一化，后续破坏性版本会移除；这里同时注册两种键，
// 冒号键在 rc.1+ 生效，旧点号键让 rc.4 / rc.5（Cordis 4.2）继续工作。

import { createHash, randomBytes, timingSafeEqual } from 'node:crypto';

/** 网关发往 DSH 网关插件/WebServer 的认证头（仅本机回环，不进浏览器）。 */
export const GATEWAY_AUTH_HEADER = 'x-dsh-pocket-gateway';

/** 网关回给 App 的确认头：这次响应的上游认证由网关注入，不需要 dsh-auth-* cookie。 */
export const GATEWAY_AUTH_ACK_HEADER = 'x-frp-pocket-gateway-auth';

/** DSH 0.4.0-rc.1/rc.2（Cordis 4.3）起的关联服务键名。 */
export const AUTH_SERVICE_KEY = 'connection:authentication';

/** rc.4 / rc.5（Cordis 4.2）使用的旧点号键名；rc.1 仍兼容，后续版本会移除。 */
export const LEGACY_AUTH_SERVICE_KEY = 'connection.authentication';

/** 按优先级尝试的关联服务键：先新后旧。 */
export const AUTH_SERVICE_KEYS = Object.freeze([AUTH_SERVICE_KEY, LEGACY_AUTH_SERVICE_KEY]);

/** 当前是否真的会给上游写认证头（rc.4+ provider 已就绪）。 */
export function upstreamAuthActive(auth) {
  return Boolean(auth && auth.ready !== false && typeof auth.value === 'string' && auth.value !== '');
}

function headerValue(headers, name) {
  if (!headers) return undefined;
  // rc.4 的 ConnectionTrustRequest.headers 可能是 Fetch Headers，也可能是 node:http 的普通对象
  if (typeof headers.get === 'function') {
    try {
      const v = headers.get(name);
      return v ?? undefined;
    } catch {
      return undefined;
    }
  }
  if (typeof headers !== 'object') return undefined;
  const key = Object.keys(headers).find((k) => k.toLowerCase() === name);
  if (key === undefined) return undefined;
  const value = headers[key];
  return typeof value === 'string' ? value : undefined;
}

function safeEqual(a, b) {
  // 先做定长摘要再比较：长度不同也不提前返回，避免按长度/前缀泄漏时序
  const ha = createHash('sha256').update(String(a)).digest();
  const hb = createHash('sha256').update(String(b)).digest();
  return timingSafeEqual(ha, hb);
}

/**
 * rc.4+：注册本插件的认证 provider。返回 `{ header, value, ready, peer, dispose }`。
 *
 * `connection:authentication` 这个独立服务在 rc.4 引入（当时键名写作 connection.authentication，
 * rc.1 起规范为冒号）。Cordis 对未在 inject 里声明的服务属性访问会直接抛
 * `cannot get property ... without inject`。插件顶层不能把它写进
 * inject（0.2.x 没有这个服务，写了会一直 pending、整插件不激活），所以这里开一个
 * 可选子上下文 ctx.inject([key], cb)，候选键为 AUTH_SERVICE_KEYS：
 *   - rc.1+（Cordis 4.3）：冒号键 `connection:authentication` 先命中，建 owner Peer
 *     并注册 provider，随后 ready=true；旧点号键被归一化到同一服务，回调看到已尝试即返回；
 *   - rc.4 / rc.5（Cordis 4.2）：冒号键一直 pending，旧点号键命中并注册；
 *   - 旧版 DSH：子上下文一直 pending，provider 不注册、ready 保持 false，
 *     网关照旧走 launch token，applyUpstreamAuth 也不会写认证头。
 *
 * @param {object} ctx plugin context（顶层已 inject connection）
 * @param {{ log?: { warn?: Function } }} [opts]
 */
export function installUpstreamAuth(ctx, { log } = {}) {
  if (typeof ctx?.inject !== 'function') return null;
  const value = randomBytes(32).toString('hex');
  let peer = null;
  let unregister = null;
  let disposed = false;
  // 只尝试第一个就绪的服务键：rc.1 会同时命中冒号与点号两个候选，
  // 注册失败时也不再用另一个别名重试（避免重复建 Peer / 双份告警）。
  let attempted = false;

  const cleanup = async () => {
    try {
      const r = unregister?.();
      if (r && typeof r.then === 'function') await r;
    } catch {
      /* 已清理 */
    }
    unregister = null;
    try {
      await peer?.dispose?.();
    } catch {
      /* 已清理 */
    }
    peer = null;
    auth.ready = false;
  };

  /** 撤销 provider 注册并释放 owner Peer；重复调用安全。 */
  async function dispose() {
    if (disposed) return;
    disposed = true;
    await cleanup();
  }

  const auth = {
    header: GATEWAY_AUTH_HEADER,
    value,
    ready: false,
    get peer() {
      return peer;
    },
    dispose,
  };

  let attached = 0;
  for (const key of AUTH_SERVICE_KEYS) {
    try {
      ctx.inject([key], (sub) => {
        if (disposed || attempted) return;
        attempted = true;
        let connection;
        let authentication;
        try {
          connection = sub.connection;
          authentication = sub.connection.authentication;
        } catch (err) {
          log?.warn?.(`frp-pocket: 上游认证不可用 | ${err?.message ?? err}`);
          return;
        }
        if (typeof authentication?.register !== 'function' || typeof connection?.createPeer !== 'function') {
          log?.warn?.('frp-pocket: 上游认证服务缺少 register/createPeer');
          return;
        }
        try {
          peer = connection.createPeer({ principal: { kind: 'owner' } });
          unregister = authentication.register({
            authenticate(request) {
              const got = headerValue(request?.headers, GATEWAY_AUTH_HEADER);
              if (typeof got !== 'string' || !safeEqual(got, value)) return undefined;
              return peer?.signal?.aborted ? undefined : peer;
            },
          });
          auth.ready = true;
        } catch (err) {
          // 注册失败不拖垮插件：网关还会起，但 rc.4 上游请求会 401；日志里留下线索
          try {
            const r = unregister?.();
            if (r && typeof r.then === 'function') r.catch(() => {});
          } catch {
            /* 注册失败路径，忽略清理异常 */
          }
          try {
            const p = peer?.dispose?.();
            if (p && typeof p.then === 'function') p.catch(() => {});
          } catch {
            /* 注册失败路径，忽略清理异常 */
          }
          peer = null;
          unregister = null;
          try {
            log?.warn?.(`frp-pocket: 上游认证注册失败 | ${err?.message ?? err}`);
          } catch {
            /* 日志失败不影响主流程 */
          }
        }
      });
      attached += 1;
    } catch (err) {
      try {
        log?.warn?.(`frp-pocket: 上游认证子上下文创建失败 | ${err?.message ?? err}`);
      } catch {
        /* 日志失败不影响主流程 */
      }
    }
  }
  if (attached === 0) return null;
  return auth;
}

/**
 * 剥掉客户端伪造的网关认证头，再按需写入真实 secret（旧版无 auth 时不写）。
 * headers 应已由 loopbackAuthority 规整为小写键。
 */
export function applyUpstreamAuth(headers, auth) {
  const names = new Set([GATEWAY_AUTH_HEADER, GATEWAY_AUTH_ACK_HEADER]);
  if (typeof auth?.header === 'string' && auth.header) names.add(auth.header.toLowerCase());
  for (const key of Object.keys(headers)) {
    if (names.has(key.toLowerCase())) delete headers[key];
  }
  if (upstreamAuthActive(auth)) {
    headers[(auth.header || GATEWAY_AUTH_HEADER).toLowerCase()] = auth.value;
  }
  return headers;
}

/** 旧版 DSH 从 connection.authenticatedUrl 取 launch token；rc.4+ 没有该方法则返回 ''。 */
export function readLaunchToken(ctx) {
  try {
    if (typeof ctx?.connection?.authenticatedUrl !== 'function') return '';
    const url = new URL(ctx.connection.authenticatedUrl('http://127.0.0.1/'));
    return url.searchParams.get('token') ?? '';
  } catch {
    return '';
  }
}
