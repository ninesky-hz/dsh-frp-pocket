// 网关 → rc.4 上游：HTTP 与 WebSocket 两条代理路径都要带上认证头，且不能被客户端伪造
import { test, before, after, afterEach } from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { createHash } from 'node:crypto';

import { loadConfig } from '../lib/config.mjs';
import { authCookie, makeHome, rawRequest, startGateway } from './helpers.mjs';
import { GATEWAY_AUTH_ACK_HEADER, GATEWAY_AUTH_HEADER } from '../lib/upstream-auth.mjs';

const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const SECRET = 'b'.repeat(64);

async function startCapturingUpstream() {
  const seen = [];
  const server = http.createServer((req, res) => {
    seen.push({ type: 'http', url: req.url, headers: { ...req.headers } });
    if (String(req.url).startsWith('/reject')) {
      res.writeHead(401, { 'content-type': 'application/json; charset=utf-8' });
      res.end('{"error":"unauthorized"}');
      return;
    }
    res.writeHead(200, { 'content-type': 'text/html; charset=utf-8' });
    res.end('<!doctype html><html><body>UPSTREAM-OK</body></html>');
  });
  server.on('upgrade', (req, socket) => {
    seen.push({ type: 'upgrade', url: req.url, headers: { ...req.headers } });
    const key = req.headers['sec-websocket-key'];
    const accept = createHash('sha1').update(`${key}${WS_GUID}`).digest('base64');
    socket.write(
      'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n' +
        `Sec-WebSocket-Accept: ${accept}\r\n\r\n`,
    );
    socket.on('error', () => {});
    socket.on('data', () => {});
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  return {
    port: server.address().port,
    seen,
    close: () => new Promise((r) => server.close(() => r())),
  };
}

let home;
let cfg;
let upstream;
before(async () => {
  home = makeHome();
  cfg = loadConfig();
  upstream = await startCapturingUpstream();
});
after(async () => {
  await upstream.close();
  home.cleanup();
});

let gw = null;
afterEach(async () => {
  if (gw) await gw.close();
  gw = null;
});

test('HTTP 代理：上游看到网关注入的认证头，客户端伪造值被覆盖', async () => {
  gw = await startGateway({
    upstreamPort: upstream.port,
    cfg,
    upstreamAuth: { header: GATEWAY_AUTH_HEADER, value: SECRET },
  });
  const res = await fetch(`http://127.0.0.1:${gw.port}/some/page`, {
    headers: { cookie: authCookie(cfg), 'X-DSH-Pocket-Gateway': 'forged' },
  });
  assert.equal(res.status, 200);
  await res.text();
  assert.equal(res.headers.get(GATEWAY_AUTH_ACK_HEADER), '1', 'rc.4/rc.5 成功响应应带网关认证确认头');
  const hit = upstream.seen.find((r) => r.type === 'http' && r.url === '/some/page');
  assert.ok(hit, '上游应收到 HTTP 请求');
  assert.equal(hit.headers[GATEWAY_AUTH_HEADER], SECRET);
  assert.equal(hit.headers.host, `127.0.0.1:${upstream.port}`);
});

test('WebSocket 升级代理：上游同样看到认证头，客户端伪造值被覆盖', async () => {
  gw = await startGateway({
    upstreamPort: upstream.port,
    cfg,
    upstreamAuth: { header: GATEWAY_AUTH_HEADER, value: SECRET },
  });
  const res = await rawRequest(
    gw.port,
    'GET /api/events.mux HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n' +
      `Cookie: ${authCookie(cfg)}\r\n` +
      `X-DSH-Pocket-Gateway: forged\r\n` +
      'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n',
  );
  assert.equal(res.status, 101, res.head);
  res.socket.destroy();
  const hit = upstream.seen.find((r) => r.type === 'upgrade' && r.url === '/api/events.mux');
  assert.ok(hit, '上游应收到 upgrade 请求');
  assert.equal(hit.headers[GATEWAY_AUTH_HEADER], SECRET);
});

test('旧版（无 upstreamAuth）：不额外注入认证头，且剥掉客户端伪造的同名头', async () => {
  upstream.seen.length = 0;
  gw = await startGateway({ upstreamPort: upstream.port, cfg });
  const res = await fetch(`http://127.0.0.1:${gw.port}/old/page`, {
    headers: { cookie: authCookie(cfg), 'X-DSH-Pocket-Gateway': 'forged' },
  });
  assert.equal(res.status, 200);
  await res.text();
  assert.equal(res.headers.get(GATEWAY_AUTH_ACK_HEADER), null, '旧版不应误报网关认证确认头');
  const hit = upstream.seen.find((r) => r.type === 'http' && r.url === '/old/page');
  assert.ok(hit);
  assert.equal(hit.headers[GATEWAY_AUTH_HEADER], undefined);
});

test('上游 401/403 不带网关认证确认头（避免 App 把被拒请求当已认证）', async () => {
  upstream.seen.length = 0;
  gw = await startGateway({
    upstreamPort: upstream.port,
    cfg,
    upstreamAuth: { header: GATEWAY_AUTH_HEADER, value: SECRET, ready: true },
  });
  const res = await fetch(`http://127.0.0.1:${gw.port}/reject/page`, {
    headers: { cookie: authCookie(cfg) },
  });
  assert.equal(res.status, 401);
  assert.equal(res.headers.get(GATEWAY_AUTH_ACK_HEADER), null);
  await res.text();
  const hit = upstream.seen.find((r) => r.type === 'http' && r.url === '/reject/page');
  assert.ok(hit);
  assert.equal(hit.headers[GATEWAY_AUTH_HEADER], SECRET);
});
