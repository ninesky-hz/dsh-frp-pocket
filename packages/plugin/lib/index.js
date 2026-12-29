// dsh-frp-pocket 宿主插件入口
//
// 职责：读配置 → 起 PIN 网关（默认 127.0.0.1:3081）→ 需要时起 frpc → 注册设置页 RPC。
// 契约：docs/CONTRACT.md §2/§3/§4/§5/§6。任何一步失败都只记日志，不能拖垮 DSH。

import { loadConfig, readConfig, normalizeDomains, getSessionKey, updateConfig, paths } from './config.mjs';
import { createGateway } from './gateway.mjs';
import { createFrpcManager } from './frpc.mjs';
import { installRpc } from './rpc.mjs';
import { createRestartController, readRestartMarker } from './restart.mjs';
import { checkDomain, findFreeDomain } from './check.mjs';

import { readFileSync, statSync } from 'node:fs';
import { detectDshVersion } from './dsh-version.mjs';
import { installUpstreamAuth, readLaunchToken } from './upstream-auth.mjs';

export const name = 'dsh-frp-pocket';

/** webServer 供网关反代，connection 提供 launch token / 上游认证与 RPC 栅栏。 */
export const inject = ['connection', 'webServer'];

/**
 * 插件版本：直接读自己的 package.json。
 * 之前这里是硬编码常量，升版本只改了清单，面板与 /api/info 仍报旧号（0.2.0 发布时踩过）。
 */
function readOwnVersion() {
  try {
    const pkg = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8'));
    return typeof pkg.version === 'string' ? pkg.version : '0.0.0';
  } catch {
    return '0.0.0';
  }
}

const VERSION = readOwnVersion();

/** 供测试与外部断言：插件版本一端取 package.json，只有这一个来源。 */
export const version = VERSION;

function makeLog(ctx) {
  const logger = ctx?.logger;
  const wrap = (level) => (msg) => {
    try {
      const fn = logger?.[level];
      if (typeof fn === 'function') fn.call(logger, typeof msg === 'string' ? new Error(msg) : msg);
    } catch {
      /* 日志失败不影响主流程 */
    }
  };
  return { info: wrap('info'), warn: wrap('warn'), error: wrap('error') };
}

/**
 * rc.1/rc.2（同为 Cordis 4.3）的 Fiber 提供 signal：插件开始卸载时 abort。
 * rc.5 及更早没有该属性，返回 null，调用方回退到轮询 isDisposed。
 */
function getFiberSignal(ctx) {
  try {
    const signal = ctx?.fiber?.signal;
    return signal && typeof signal.aborted === 'boolean' ? signal : null;
  } catch {
    return null;
  }
}

/**
 * 等 webServer 拿到端口（插件可能在 listen 之前 apply）。
 * signal 可被打断（rc.1/rc.2 卸载时 abort），isDisposed 是旧版 DSH 的兜底。
 */
async function waitForUpstreamPort(ctx, timeoutMs = 8000, { signal = null, isDisposed = () => false } = {}) {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    if (isDisposed() || signal?.aborted) return 0;
    const port = Number(ctx?.webServer?.port);
    if (Number.isInteger(port) && port > 0) return port;
    const left = deadline - Date.now();
    if (left <= 0) return 0;
    await new Promise((resolve) => {
      let done = false;
      let timer = null;
      const finish = () => {
        if (done) return;
        done = true;
        if (timer) clearTimeout(timer);
        signal?.removeEventListener?.('abort', finish);
        resolve();
      };
      timer = setTimeout(finish, Math.min(200, left));
      signal?.addEventListener?.('abort', finish, { once: true });
    });
  }
}

/**
 * 启动隧道前的域名预检：问面板「这个名字被别人占了吗」。
 *
 * 面板配了（frp.checkUrl）且是自动命名（autoDomain）时才动，被占就先换一个再启动 ——
 * 这样用户连 frps 那句 `router config conflict` 都看不到。
 * 面板没配 / 连不上 / 超时 / 数据不对：一律当「查不到」，照常启动，绝不阻塞。
 *
 * @returns {Promise<{changed:boolean, from?:string, to?:string, error?:string} | null>}
 */
export async function preflightDomain(
  getConfig,
  log,
  { fresh = true, check = checkDomain, pick = findFreeDomain, persist = updateConfig } = {},
) {
  const cfg = getConfig();
  const frp = cfg?.frp ?? {};
  const base = frp.checkUrl;
  const current = (frp.customDomains ?? [])[0] ?? '';
  if (!base || !current) return null;

  const probe = await check(base, current);
  if (!probe.ok) {
    log.info(`frp-pocket: 域名占用查询跳过（${probe.error}）| domain check skipped`);
    return null;
  }
  if (!probe.taken) {
    log.info(`frp-pocket: 域名 ${current} 空闲 | domain free`);
    return null;
  }
  if (!frp.autoDomain || !frp.domainSuffix) {
    log.warn(
      `frp-pocket: 域名 ${current} 已被别的机器占用；因为是手填域名，不自动更换 | domain taken, not auto-renaming`,
    );
    return { changed: false, from: current, error: 'domain_taken' };
  }
  // 重启时面板里的“占用”可能就是自己上次注册还没清掉，或者干脆是离线记录。
  // 已保存的自动域名一律沿用；真冲突由 frpc 的 router config conflict 自愈处理。
  if (!fresh) {
    log.info(
      `frp-pocket: 域名 ${current} 已保存，跳过启动前自动更换（避免把旧注册误判为占用）| domain kept`,
    );
    return null;
  }

  const picked = await pick(base, frp.domainSuffix);
  if (picked.error && !picked.domain) {
    log.warn(`frp-pocket: 找不到可用域名（${picked.error}），沿用 ${current} | no free domain`);
    return { changed: false, from: current, error: picked.error };
  }
  const next = persist({
    frp: { customDomains: [picked.domain], publicUrl: `https://${picked.domain}`, autoDomain: true },
  });
  log.info(
    `frp-pocket: 域名 ${current} 已被占用 → 启动前换成 ${picked.domain}${
      picked.error ? `（${picked.error}）` : ''
    } | domain rotated before start`,
  );
  return { changed: true, from: current, to: picked.domain, config: next };
}

export function apply(ctx, config = {}) {
  const log = makeLog(ctx);
  const configFile = paths().config;
  const configStamp = () => {
    try {
      const st = statSync(configFile);
      return `${st.mtimeMs}:${st.size}`;
    } catch {
      return '';
    }
  };
  // loadConfig 只有 customDomains 为空且 autoDomain 打开时才会生成新域名。
  // 先记住启动前是否已经有合法域名：已有就说明这次是重启沿用，不该再预检换名。
  const persistedBeforeStart = readConfig();
  const hadPersistedDomain =
    normalizeDomains(persistedBeforeStart?.frp?.customDomains).length > 0;
  let current = loadConfig();
  let currentStamp = configStamp();

  /**
   * 配置对账：外部改过 config.json（CLI、手工编辑、别的进程）就重新加载，
   * 免得面板「重启隧道」时又把内存里的旧值写回磁盘。
   */
  const liveConfig = () => {
    const stamp = configStamp();
    if (stamp && stamp !== currentStamp) {
      try {
        current = loadConfig();
        currentStamp = stamp;
      } catch {
        /* 文件正在写：保留上一次有效值 */
      }
    }
    return current;
  };
  const sessionKey = getSessionKey();

  const frpc = createFrpcManager({ getConfig: liveConfig, log });
  const restart = createRestartController({ getConfig: liveConfig, log });
  const lastRestart = readRestartMarker();
  if (lastRestart) {
    // 重启后第一件事：把「这次是被远程重启的」写进日志，方便事后对时间线
    log.info(
      `frp-pocket: 上次远程重启 ${new Date(lastRestart.at).toISOString()} mode=${lastRestart.mode} by=${lastRestart.by ?? '-'}`,
    );
  }

  // 生命周期：apply 只做同步登记并立刻返回，真正的启动流程放进后台任务。
  // 原因（rc.1 Cordis 4.3 实测）：apply 返回的 Promise 没结束前 fiber 处于 LOADING，
  // 此时 dispose() 只会等 apply 结束才进入 _unload 去 abort fiber.signal —— 在 apply
  // 里 await 启动流程反而无法被 signal 打断。改成后台任务后：rc.1 卸载会先 abort
  // fiber.signal 并等 ctx.fiber.task 结束，再跑 effect disposer；旧版没有 signal/task，
  // 由 disposer 置 unloaded 让等待循环在下一轮（≤200ms）退出。
  let unloaded = false;
  let gateway = null;
  let upstreamAuth = null;
  let disposeRpc = null;
  let frpcStopped = false;
  let startupDone = null;
  const signal = getFiberSignal(ctx);
  const stopping = () => unloaded || signal?.aborted === true;

  // 幂等收尾：卸载当下先收一遍已存在的资源；若后台启动还在 await，等它落地后再收一遍，
  // 防止「卸载时网关还没建好、建好后没人关」。
  const releaseResources = () => {
    if (!frpcStopped) {
      frpcStopped = true;
      try {
        frpc.stop();
      } catch (err) {
        log.warn(`frp-pocket: 停止 frpc 出错 | ${err?.message ?? err}`);
      }
    }
    const gw = gateway;
    gateway = null;
    if (gw) {
      try {
        const closed = gw.close?.();
        if (closed && typeof closed.catch === 'function') closed.catch(() => {});
      } catch (err) {
        log.warn(`frp-pocket: 关闭网关出错 | ${err?.message ?? err}`);
      }
    }
    const rpc = disposeRpc;
    disposeRpc = null;
    if (rpc) {
      try {
        rpc();
      } catch (err) {
        log.warn(`frp-pocket: 卸载 RPC 出错 | ${err?.message ?? err}`);
      }
    }
    const auth = upstreamAuth;
    upstreamAuth = null;
    if (auth) {
      try {
        const disposed = auth.dispose?.();
        if (disposed && typeof disposed.catch === 'function') disposed.catch(() => {});
      } catch (err) {
        log.warn(`frp-pocket: 注销上游认证出错 | ${err?.message ?? err}`);
      }
    }
  };

  ctx.effect(() => () => {
    unloaded = true;
    releaseResources();
    if (!startupDone) return;
    return startupDone.then(() => releaseResources());
  });

  const runStartup = async () => {
  const upstreamPort = await waitForUpstreamPort(ctx, 8000, { signal, isDisposed: () => unloaded });
  if (stopping()) {
    log.info('frp-pocket: 插件在启动完成前被卸载，取消启动 | startup cancelled');
    return;
  }
  if (!upstreamPort) {
    log.warn('frp-pocket: 拿不到 dsh web 端口，网关未启动 | upstream port unavailable');
  }

  // rc.4+：注册本插件的 authentication provider（rc.1 起用 connection:authentication），
  // 网关发往上游时带 secret 头；旧版 DSH 保持未就绪，继续走 launch token。
  upstreamAuth = installUpstreamAuth(ctx, { log });

  if (upstreamPort) {
    // 端口被占用只记日志：用户仍可用设置页改端口后重启。
    try {
      const created = await createGateway({
        port: current.gateway.port,
        host: current.gateway.bind,
        upstream: { host: '127.0.0.1', port: upstreamPort },
        getConfig: liveConfig,
        sessionKey,
        version: VERSION,
        dshVersion: config?.dshVersion ?? detectDshVersion(),
        launchToken: () => readLaunchToken(ctx),
        upstreamAuth,
        frpc,
        restart,
        log,
      });
      if (stopping()) {
        // 卸载清理已经跑过，这时才建好的网关没人负责关闭，在这里收尾
        try {
          const closed = created?.close?.();
          if (closed && typeof closed.catch === 'function') closed.catch(() => {});
        } catch {
          /* 卸载路径，忽略关闭异常 */
        }
        return;
      }
      gateway = created;
      log.info(`frp-pocket: 网关已监听 ${gateway.bind}:${gateway.port} → 127.0.0.1:${upstreamPort}`);
    } catch (err) {
      if (stopping()) return;
      log.warn(`frp-pocket: 网关启动失败 | ${err?.code ?? ''} ${err?.message ?? err}`);
    }
  }

  if (stopping()) return;
  disposeRpc = installRpc(ctx, {
    getConfig: liveConfig,
    saveConfig: (patch) => {
      current = updateConfig(patch);
      currentStamp = configStamp();
      return current;
    },
    frpc,
    gateway: gateway ? { port: gateway.port, bind: gateway.bind } : null,
    version: VERSION,
    log,
  });

  if (current.frp.enabled && current.frp.serverAddr) {
    // 先问面板这句「域名被占了吗」：查不到就照常启动，别让查询本身变成故障点
    try {
      const pre = await preflightDomain(liveConfig, log, { fresh: !hadPersistedDomain });
      if (pre?.changed) {
        current = pre.config;
        currentStamp = configStamp();
      }
    } catch (err) {
      log.warn(`frp-pocket: 域名预检异常，按原样启动 | ${err?.message ?? err}`);
    }
    if (stopping()) return;
    const result = frpc.start();
    if (result && result.ok === false) log.warn(`frp-pocket: frpc 启动失败 | ${result.error}`);
  }
  };

  // rc.1/rc.2：把启动流程登记为 fiber 的活跃任务，卸载会等它收尾后再释放资源。
  // 旧版 Cordis 没有 task()，直接跑同一个 async 函数即可。
  let task;
  if (typeof ctx?.fiber?.task === 'function') {
    try {
      task = ctx.fiber.task(runStartup);
    } catch {
      task = null; // fiber 已不在运行态（极端时序）：退回普通后台任务
    }
  }
  if (!task) task = runStartup();
  startupDone = Promise.resolve(task).catch((err) => {
    if (!stopping()) log.warn(`frp-pocket: 启动流程异常 | ${err?.message ?? err}`);
  });
}
