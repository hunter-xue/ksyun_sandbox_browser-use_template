/**
 * sandbox-proxy.js — 三通道统一入口（单进程，无 Nginx）
 *
 * 一个 node 进程同时监听三个端口，替代原先 websockify.js + 2×auth-proxy.js：
 *   :6080  noVNC  静态页 + VNC WebSocket → TigerVNC 127.0.0.1:5900
 *   :9222  CDP    → chromium 127.0.0.1:9223（重写 webSocketDebuggerUrl）
 *   :8931  MCP    → playwright-mcp 127.0.0.1:8932（纯透传）
 *
 * 合并动机：原先 3 个进程各跑一份 node 运行时（每次 exec 都要加载 85MB 的 node），
 * 合并后只剩 1 份，省内存也省启动时间。
 *
 * 鉴权只有一种方式：URL 路径首段必须是 ACCESS_KEY
 *   noVNC  http://host:6080/<KEY>/          → 302 到 vnc.html，path 指向 /<KEY>/websockify
 *          ws://host:6080/<KEY>/websockify  → 唯一控制通道，其余一律 403
 *   CDP    http://host:9222/<KEY>/json/version
 *   MCP    http://host:8931/<KEY>/mcp
 *
 * 为什么不用 Header：Playwright connect_over_cdp() 和 MCP 客户端只接受 URL，
 * 无法注入自定义请求头；路径式是唯一能同时覆盖 HTTP 请求和 WebSocket 握手的方案。
 *
 * noVNC 静态文件（vnc.html / core/*.js / *.css）不含敏感信息，也不构成控制能力，
 * 免鉴权放行以保证页面能正常加载；真正能操控浏览器的只有 VNC WebSocket。
 *
 * 安全机制：
 *   - Key 比较 crypto.timingSafeEqual；错误 Key 按来源 IP 限速（防暴力破解）
 *   - CDP WS URL 重写结果带 Cache-Control: no-store（防 Host 头注入的缓存投毒），
 *     对外 Host 可用 CDP_PUBLIC_HOST 显式指定（网关部署推荐）
 *   - HTTP 方法白名单（拒 TRACE/CONNECT 等）；请求体 2MB 上限，超限 413
 *   - 全部自有响应带 Cache-Control: no-store + Referrer-Policy: no-referrer
 *     + X-Content-Type-Options: nosniff（经 send() 统一注入）
 *
 * 超时策略：
 *   - server.requestTimeout = 0：MCP streamable HTTP（SSE）长连接不受 Node
 *     默认 300s 掐断（该 timer 请求开始时设置、响应完成才清除）
 *   - server.keepAliveTimeout = 30s：防慢速请求占用连接
 *   - upstream.setTimeout 60s 仅约束「上游响应头到达前」，响应开始后清零
 *
 * 环境变量：
 *   ACCESS_KEY            8-128 位 [A-Za-z0-9._~-]
 *   NOVNC_PORT CDP_PORT MCP_PORT   对外监听端口（默认 6080 / 9222 / 8931）
 *   VNC_PORT              TigerVNC 端口（默认 5900）
 *   CDP_WS_PROTO          强制 ws / wss（默认按 x-forwarded-proto 推断，兜底 wss）
 *   CDP_PUBLIC_HOST       重写 WS URL 时使用的对外 Host（默认取请求 Host 头）
 *   AUTH_FAIL_LIMIT       60s 窗口内错误 Key 上限，超限 429（默认 30，0=关闭）
 */
const net = require('net');
const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { WebSocketServer } = require('/usr/local/lib/node_modules/ws');

const ACCESS_KEY = process.env.ACCESS_KEY || '';
const NOVNC_PORT = parseInt(process.env.NOVNC_PORT || '6080', 10);
const VNC_PORT = parseInt(process.env.VNC_PORT || '5900', 10);
const CDP_PORT = parseInt(process.env.CDP_PORT || '9222', 10);
const MCP_PORT = parseInt(process.env.MCP_PORT || '8931', 10);

const CDP_TARGET = 9223;   // chromium --remote-debugging-port
const MCP_TARGET = 8932;   // playwright-mcp --port
const TARGET_HOST = '127.0.0.1';

const NOVNC_ROOT = path.resolve('/usr/share/novnc');
const WS_PATH = '/websockify';
const KEY_PREFIX = `/${ACCESS_KEY}`;

const MAX_BODY = 2 * 1024 * 1024;        // 请求体上限（CDP/MCP 请求都很小）
const UPSTREAM_TIMEOUT = 60000;          // 仅约束「上游响应头到达前」，避免半开连接堆积
const MAX_BUFFERED = 4 * 1024 * 1024;    // VNC 背压阈值

const AUTH_FAIL_LIMIT = parseInt(process.env.AUTH_FAIL_LIMIT || '30', 10);
const PUBLIC_HOST = process.env.CDP_PUBLIC_HOST || '';
const ALLOWED_METHODS = new Set(['GET', 'POST', 'PUT', 'DELETE', 'HEAD', 'OPTIONS']);

const MIME = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.mjs': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.png': 'image/png',
  '.svg': 'image/svg+xml',
  '.ico': 'image/x-icon',
  '.ttf': 'font/ttf',
  '.woff': 'font/woff',
  '.woff2': 'font/woff2',
};

if (!/^[A-Za-z0-9._~-]{8,128}$/.test(ACCESS_KEY)) {
  console.error('[sandbox-proxy] FATAL: ACCESS_KEY 必须是 8-128 位 [A-Za-z0-9._~-]');
  process.exit(1);
}

// ---------------------------------------------------------------- 公共工具

function safeEqual(a, b) {
  const ba = Buffer.from(a, 'utf8');
  const bb = Buffer.from(b, 'utf8');
  return ba.length === bb.length && crypto.timingSafeEqual(ba, bb);
}

function decodePath(rawPath) {
  try {
    return decodeURIComponent(rawPath);
  } catch {
    return null;
  }
}

function send(res, code, headers, body) {
  res.writeHead(code, {
    'Cache-Control': 'no-store',
    'Referrer-Policy': 'no-referrer',
    'X-Content-Type-Options': 'nosniff',
    ...headers,
  });
  res.end(body);
}

function deny(res) {
  send(res, 403, { 'Content-Type': 'text/plain; charset=utf-8' }, 'Forbidden');
}

function fail(res, code, text) {
  if (!res.headersSent) {
    // 与 deny() 保持一致：所有自有响应统一带安全头
    send(res, code, { 'Content-Type': 'text/plain; charset=utf-8' }, text);
  } else {
    res.end(text);
  }
}

// ---- 错误 Key 暴力破解限速（按来源 IP，60s 滑动窗口）----
const failWindow = new Map(); // ip -> {count, resetAt}

function isThrottled(ip) {
  if (AUTH_FAIL_LIMIT <= 0) return false;
  const e = failWindow.get(ip);
  return !!e && e.resetAt > Date.now() && e.count >= AUTH_FAIL_LIMIT;
}

function registerFail(ip) {
  if (AUTH_FAIL_LIMIT <= 0) return;
  const now = Date.now();
  let e = failWindow.get(ip);
  if (!e || e.resetAt <= now) { e = { count: 0, resetAt: now + 60000 }; failWindow.set(ip, e); }
  e.count += 1;
  // 防止 Map 被海量伪造 IP 撑爆
  if (failWindow.size > 10000) {
    for (const [k, v] of failWindow) if (v.resetAt <= now) failWindow.delete(k);
    if (failWindow.size > 10000) failWindow.clear();
  }
}

function clearFails(ip) { failWindow.delete(ip); }

function tooMany(res) {
  send(res, 429, { 'Content-Type': 'text/plain; charset=utf-8', 'Retry-After': '60' },
    'Too Many Requests');
}

function rejectSocket(socket, code, text) {
  socket.write(`HTTP/1.1 ${code} ${text}\r\nConnection: close\r\n\r\n`);
  socket.destroy();
}

/**
 * 剥离平台网关的 access_token，其余查询参数原样保留（不重新编码）。
 * Chrome CDP 和 playwright-mcp 都不认 access_token，必须在转发前去掉。
 */
function splitQuery(query) {
  let accessToken = null;
  const kept = [];
  for (const pair of query.split('&')) {
    if (!pair) continue;
    const eq = pair.indexOf('=');
    const name = eq >= 0 ? pair.slice(0, eq) : pair;
    if (name === 'access_token') {
      if (accessToken === null) accessToken = eq >= 0 ? pair.slice(eq + 1) : '';
      continue;
    }
    kept.push(pair);
  }
  return { query: kept.join('&'), accessToken };
}

/**
 * 校验路径首段是否为 Key。
 * @returns {{path: string, accessToken: string|null}|null} 转发路径，鉴权失败返回 null
 */
function authorize(url) {
  const qIdx = url.indexOf('?');
  const rawPath = qIdx >= 0 ? url.slice(0, qIdx) : url;
  const { query, accessToken } = splitQuery(qIdx >= 0 ? url.slice(qIdx + 1) : '');

  const segs = rawPath.split('/');
  if (segs.length < 2) return null;

  let first;
  try {
    first = decodeURIComponent(segs[1]);
  } catch {
    return null;
  }
  if (!safeEqual(first, ACCESS_KEY)) return null;

  const rest = '/' + segs.slice(2).join('/');
  return { path: rest + (query ? '?' + query : ''), accessToken };
}

/**
 * 外部访问是否走 HTTPS，决定重写出的 WS 地址用 ws:// 还是 wss://
 * 优先级：CDP_WS_PROTO > x-forwarded-proto > TLS 直连 > 默认 wss
 */
function detectWsProtocol(req) {
  const override = process.env.CDP_WS_PROTO;
  if (override === 'ws' || override === 'wss') return override;

  const fwd = (req.headers['x-forwarded-proto'] || '').toLowerCase();
  if (fwd === 'https' || fwd === 'wss') return 'wss';
  if (fwd === 'http' || fwd === 'ws') return 'ws';

  if (req.socket && req.socket.encrypted) return 'wss';
  return 'wss';
}

/**
 * 重写 WS URL 时使用的对外 Host。
 * 优先 CDP_PUBLIC_HOST（网关部署显式配置，最稳）；否则取请求 Host 头，
 * 但只接受 host[:port] 字符形态（拒绝 / \ 空白等可注入字符），兜底用本地地址。
 * 注意：Host 头可被客户端伪造，因此重写结果另带 Cache-Control: no-store，
 * 使「缓存投毒让第三方拿到指向攻击者主机的 WS URL」不可行。
 */
function safeHostHeader(req, listenPort) {
  if (PUBLIC_HOST) return PUBLIC_HOST;
  const h = Array.isArray(req.headers.host) ? req.headers.host[0] : (req.headers.host || '');
  if (/^[A-Za-z0-9._~\-\[\]:]{1,255}$/.test(h)) return h;
  return `${req.socket.remoteAddress}:${listenPort}`;
}

/**
 * 把 Chrome 返回的内网 webSocketDebuggerUrl 改写成外部可达地址：
 *   ws://127.0.0.1:9223/devtools/... → [wss|ws]://<Host>/<KEY>/devtools/...
 * 并把 access_token 拼回 query，供平台网关对 WS 握手鉴权。
 */
function rewriteCdpWs(body, hostHeader, wsProto, accessToken) {
  const internal = `ws://${TARGET_HOST}:${CDP_TARGET}/`;
  const external = `${wsProto}://${hostHeader}/${ACCESS_KEY}/`;
  const suffix = accessToken ? `?access_token=${accessToken}` : '';
  const swap = (u) => (typeof u === 'string' && u.startsWith(internal)
    ? external + u.slice(internal.length) + suffix
    : u);

  try {
    const data = JSON.parse(body);
    for (const item of Array.isArray(data) ? data : [data]) {
      if (item && typeof item === 'object' && typeof item.webSocketDebuggerUrl === 'string') {
        item.webSocketDebuggerUrl = swap(item.webSocketDebuggerUrl);
      }
    }
    return JSON.stringify(data);
  } catch {
    return body.split(internal).join(external);
  }
}

// ------------------------------------------------- CDP / MCP 鉴权代理（共用）

/**
 * @param {object} o
 * @param {number} o.listen   对外端口
 * @param {number} o.target   上游端口
 * @param {boolean} o.rewrite 是否重写 CDP webSocketDebuggerUrl
 */
function createAuthProxy({ listen, target, rewrite }) {
  const server = http.createServer((req, res) => {
    const ip = req.socket.remoteAddress || '';
    if (isThrottled(ip)) return tooMany(res);
    if (!ALLOWED_METHODS.has(req.method)) return fail(res, 405, 'Method Not Allowed');
    const declared = parseInt(req.headers['content-length'] || '0', 10);
    if (declared > MAX_BODY) return fail(res, 413, 'Payload Too Large');

    const auth = authorize(req.url || '/');
    if (!auth) {
      registerFail(ip);
      return deny(res);
    }
    clearFails(ip);

    const upstream = http.request({
      host: TARGET_HOST,
      port: target,
      method: req.method,
      path: auth.path,
      headers: { ...req.headers, host: `${TARGET_HOST}:${target}` },
    }, (upRes) => {
      // 响应已开始（可能是 MCP 的 SSE 长连接），不能再按空闲超时掐断
      upstream.setTimeout(0);

      const ctype = upRes.headers['content-type'] || '';
      if (!rewrite || !ctype.includes('application/json')) {
        res.writeHead(upRes.statusCode, upRes.headers);
        return upRes.pipe(res);
      }
      const chunks = [];
      upRes.on('data', (c) => chunks.push(c));
      upRes.on('end', () => {
        const body = rewriteCdpWs(
          Buffer.concat(chunks).toString('utf8'),
          safeHostHeader(req, listen),
          detectWsProtocol(req),
          auth.accessToken,
        );
        // no-store：防止含 Key 的 WS URL 被中间缓存复用（Host 头注入的缓存投毒）
        res.writeHead(upRes.statusCode, {
          ...upRes.headers,
          'content-length': Buffer.byteLength(body),
          'cache-control': 'no-store',
          'referrer-policy': 'no-referrer',
          'x-content-type-options': 'nosniff',
        });
        res.end(body);
      });
    });

    upstream.setTimeout(UPSTREAM_TIMEOUT, () => {
      upstream.destroy();
      fail(res, 504, 'Gateway Timeout');
    });
    upstream.on('error', () => fail(res, 502, 'Bad Gateway'));

    let sent = 0;
    req.on('data', (c) => {
      sent += c.length;
      if (sent > MAX_BODY) {
        fail(res, 413, 'Payload Too Large');
        req.destroy();
        upstream.destroy();
      }
    });
    req.pipe(upstream);
  });

  // WebSocket 升级：CDP 调试通道 / MCP streamable HTTP 都可能用到
  server.on('upgrade', (req, socket, head) => {
    const ip = req.socket.remoteAddress || '';
    if (isThrottled(ip)) return rejectSocket(socket, '429', 'Too Many Requests');

    const auth = authorize(req.url || '/');
    if (!auth) {
      registerFail(ip);
      return rejectSocket(socket, '403', 'Forbidden');
    }
    clearFails(ip);

    const conn = net.createConnection(target, TARGET_HOST, () => {
      const lines = [`${req.method} ${auth.path} HTTP/1.1`];
      for (const [k, v] of Object.entries(req.headers)) {
        // 跳过原始 Host：公网域名 Host 会被 Chromium 拒绝（500），
        // 与 HTTP 分支的 host: `${TARGET_HOST}:${target}` 保持一致
        if (k.toLowerCase() === 'host') continue;
        for (const one of Array.isArray(v) ? v : [v]) lines.push(`${k}: ${one}`);
      }
      lines.push(`host: ${TARGET_HOST}:${target}`);
      conn.write(`${lines.join('\r\n')}\r\n\r\n`);
      if (head && head.length) conn.write(head);
      socket.pipe(conn);
      conn.pipe(socket);
    });
    conn.on('error', () => socket.destroy());
    socket.on('error', () => conn.destroy());
    socket.on('close', () => conn.destroy());
  });

  return server;
}

// ------------------------------------------------------------ noVNC 通道

function isKeyedEntry(pathname) {
  if (!safeEqual(pathname.slice(0, KEY_PREFIX.length), KEY_PREFIX)) return false;
  const sub = pathname.slice(KEY_PREFIX.length);
  return sub === '' || sub === '/' || sub === '/vnc.html' || sub === '/index.html';
}

function createNoVncServer() {
  const server = http.createServer((req, res) => {
    const rawUrl = req.url || '/';
    const qIdx = rawUrl.indexOf('?');
    const pathname = decodePath((qIdx >= 0 ? rawUrl.slice(0, qIdx) : rawUrl) || '/');
    if (pathname === null) return send(res, 400, {}, 'Bad Request');

    // ---- 带 Key 的入口：302 到 vnc.html，并把 WS 路径指向 /<KEY>/websockify ----
    if (isKeyedEntry(pathname)) {
      const loc = `/vnc.html?autoconnect=true&path=${encodeURIComponent(ACCESS_KEY + WS_PATH)}`;
      return send(res, 302, { Location: loc }, '');
    }

    // ---- 根路径：没有 Key 就没有控制能力，给出明确提示而不是让人对着报错猜 ----
    if (pathname === '/') {
      return send(res, 401, { 'Content-Type': 'text/plain; charset=utf-8' },
        '需要 Key：请访问 /<KEY>/ 打开 noVNC 桌面');
    }

    // ---- 静态文件（免鉴权）----
    // /index.html 直接映射到 vnc.html，不依赖镜像里的符号链接：
    // legacy builder 对 COPY --from=builder 的缓存失效判断不可靠，符号链接可能残留为断链。
    const rel = pathname === '/index.html' ? '/vnc.html' : pathname;
    const filePath = path.resolve(NOVNC_ROOT, '.' + (rel === '/' ? '/vnc.html' : rel));
    if (filePath !== NOVNC_ROOT && !filePath.startsWith(NOVNC_ROOT + path.sep)) {
      return send(res, 403, { 'Content-Type': 'text/plain; charset=utf-8' }, 'Forbidden');
    }
    fs.readFile(filePath, (err, data) => {
      if (err) return send(res, 404, { 'Content-Type': 'text/plain; charset=utf-8' }, 'Not Found');
      const type = MIME[path.extname(filePath).toLowerCase()] || 'application/octet-stream';
      send(res, 200, { 'Content-Type': type, 'Cache-Control': 'no-cache' }, data);
    });
  });

  const wss = new WebSocketServer({
    noServer: true,
    handleProtocols: (protocols) => (protocols.has('binary') ? 'binary' : false),
  });

  // ---- WS 升级：唯一控制通道，路径必须是 /<KEY>/websockify ----
  server.on('upgrade', (req, socket, head) => {
    const ip = req.socket.remoteAddress || '';
    if (isThrottled(ip)) return rejectSocket(socket, '429', 'Too Many Requests');

    const pathname = decodePath((req.url || '').split('?')[0]);
    if (pathname === null || !safeEqual(pathname, KEY_PREFIX + WS_PATH)) {
      registerFail(ip);
      return rejectSocket(socket, '403', 'Forbidden');
    }
    clearFails(ip);
    wss.handleUpgrade(req, socket, head, (ws) => wss.emit('connection', ws));
  });

  wss.on('connection', (ws) => {
    ws.isAlive = true;
    ws.on('pong', () => { ws.isAlive = true; });

    const target = net.createConnection(VNC_PORT, TARGET_HOST);

    // 背压：客户端消费慢于 VNC 产出时暂停上游，防止大分辨率画面把内存吃爆
    target.on('data', (data) => {
      if (ws.readyState !== ws.OPEN) return;
      ws.send(data, { binary: true });
      if (ws.bufferedAmount > MAX_BUFFERED) {
        target.pause();
        const drain = setInterval(() => {
          if (ws.readyState !== ws.OPEN || target.destroyed) return clearInterval(drain);
          if (ws.bufferedAmount < MAX_BUFFERED / 2) {
            clearInterval(drain);
            target.resume();
          }
        }, 50);
      }
    });

    ws.on('message', (data) => {
      if (!target.destroyed) target.write(data);
    });

    const cleanup = () => {
      if (!target.destroyed) target.destroy();
      if (ws.readyState === ws.OPEN) ws.close();
    };
    target.on('end', cleanup);
    target.on('error', cleanup);
    ws.on('close', cleanup);
    ws.on('error', cleanup);
  });

  // 30 秒心跳，清理僵死连接
  const heartbeat = setInterval(() => {
    wss.clients.forEach((ws) => {
      if (!ws.isAlive) return ws.terminate();
      ws.isAlive = false;
      ws.ping();
    });
  }, 30000);
  wss.on('close', () => clearInterval(heartbeat));

  return server;
}

// ------------------------------------------------------------------ 启动

const servers = [
  [createNoVncServer(), NOVNC_PORT, `noVNC :${NOVNC_PORT} (ws 需 /<KEY>${WS_PATH})`],
  [createAuthProxy({ listen: CDP_PORT, target: CDP_TARGET, rewrite: true }), CDP_PORT,
    `CDP   :${CDP_PORT} -> ${TARGET_HOST}:${CDP_TARGET} (重写 WS URL)`],
  [createAuthProxy({ listen: MCP_PORT, target: MCP_TARGET, rewrite: false }), MCP_PORT,
    `MCP   :${MCP_PORT} -> ${TARGET_HOST}:${MCP_TARGET} (透传)`],
];

for (const [server, port, label] of servers) {
  // SSE / 流式 HTTP 长连接不受 Node 默认 300s requestTimeout 掐断。
  // requestTimeout 的 timer 在请求开始时设置、响应完成时才清除，
  // 对 MCP streamable HTTP（SSE）这类响应不关闭的连接会在 5 分钟后强制断开。
  // 请求体大小已由 MAX_BODY 2MB 上限约束，关掉 requestTimeout 不会放大攻击面。
  server.requestTimeout = 0;
  // keepAliveTimeout 防慢速请求占用连接（headersTimeout Node 默认 60s 已够用）
  server.keepAliveTimeout = 30000;
  server.on('error', (err) => {
    console.error(`[sandbox-proxy] FATAL: ${label} 监听失败: ${err.message}`);
    process.exit(1);
  });
  server.listen(port, '0.0.0.0', () => console.log(`[sandbox-proxy] ${label}`));
}
