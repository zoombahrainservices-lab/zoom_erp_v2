'use strict';

const fs = require('fs');
const http = require('http');
const https = require('https');
const path = require('path');

const API_EXACT = new Set([
  '/health',
  '/db-health',
  '/setup',
  '/login',
  '/logout',
  '/session',
  '/companies',
  '/group-overview',
  '/admin',
  '/diagnostics',
]);

const HOP = new Set([
  'connection',
  'keep-alive',
  'proxy-authenticate',
  'proxy-authorization',
  'te',
  'trailer',
  'transfer-encoding',
  'upgrade',
  'host',
  'content-length',
  'x-zoom-access',
]);

const MAX_PROXY_BYTES = 21 * 1024 * 1024;

function isApi(pathname) {
  return API_EXACT.has(pathname)
    || pathname.startsWith('/companies/')
    || pathname.startsWith('/admin/')
    || pathname.startsWith('/login/')
    || pathname.startsWith('/session/');
}

function validateServerUrl(value) {
  if (typeof value !== 'string') {
    return { ok: false, error: 'Enter the server address.' };
  }
  const trimmed = value.trim();
  if (trimmed.length === 0 || trimmed.length > 200) {
    return { ok: false, error: 'Enter the server address.' };
  }
  let parsed;
  try {
    parsed = new URL(trimmed);
  } catch {
    return { ok: false, error: 'The server address is not a valid URL.' };
  }
  if (parsed.username || parsed.password) {
    return { ok: false, error: 'The server address must not include a username or password.' };
  }
  if (parsed.search || parsed.hash || (parsed.pathname && parsed.pathname !== '/')) {
    return { ok: false, error: 'The server address must not include a path, query, or fragment.' };
  }
  if (parsed.port === '5432') {
    return { ok: false, error: 'Port 5432 is the database port and is not the accounting server.' };
  }
  const host = parsed.hostname.replace(/^\[|\]$/g, '');
  const loopback = host === 'localhost' || host === '127.0.0.1' || host === '::1';
  if (parsed.protocol === 'http:' && !loopback) {
    return {
      ok: false,
      error: 'A remote server must use https. http is only for the accounting server computer.',
    };
  }
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    return { ok: false, error: 'The server address must start with https://.' };
  }
  return {
    ok: true,
    server: parsed.origin,
    mode: loopback ? 'local' : 'remote',
  };
}

function readSettings(file) {
  try {
    const parsed = JSON.parse(fs.readFileSync(file, 'utf8'));
    const check = validateServerUrl(parsed && parsed.server);
    if (!check.ok) {
      return { configured: false, message: check.error };
    }
    return { configured: true, server: check.server, mode: check.mode };
  } catch {
    return { configured: false };
  }
}

function writeSettings(file, server) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const temporary = `${file}.${process.pid}.tmp`;
  fs.writeFileSync(temporary, `${JSON.stringify({ server })}\n`, { encoding: 'utf8' });
  if (fs.existsSync(file)) {
    fs.unlinkSync(file);
  }
  fs.renameSync(temporary, file);
}

function shellStatus(file) {
  const shell = readSettings(file);
  if (!shell.configured) {
    return {
      configured: false,
      message: shell.message || 'No accounting server is saved. Localhost is not assumed.',
    };
  }
  return { configured: true, server: shell.server, mode: shell.mode };
}

function listen(options) {
  const webRoot = path.resolve(options.webRoot);
  const settingsPath = options.settingsPath;
  const server = http.createServer((request, response) => {
    handle(request, response, { webRoot, settingsPath }).catch(() => {
      if (!response.headersSent) {
        response.writeHead(502, {
          'content-type': 'text/plain; charset=utf-8',
          'cache-control': 'private, no-store',
        });
      }
      response.end('The accounting server could not be reached.');
    });
  });
  return new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(options.port || 0, '127.0.0.1', () => {
      const address = server.address();
      resolve({
        server,
        port: address.port,
        origin: `http://127.0.0.1:${address.port}`,
        close() {
          return new Promise((done) => server.close(() => done()));
        },
      });
    });
  });
}

async function handle(request, response, context) {
  const url = new URL(request.url, 'http://127.0.0.1');
  if (url.pathname === '/client/settings' && request.method === 'GET') {
    sendJson(response, 200, shellStatus(context.settingsPath));
    return;
  }
  if (url.pathname === '/client/settings' && request.method === 'POST') {
    const body = await readBody(request, 1024);
    let parsed = {};
    try {
      parsed = JSON.parse(body || '{}');
    } catch {
      parsed = {};
    }
    const check = validateServerUrl(parsed.server);
    if (!check.ok) {
      sendJson(response, 400, { error: 'invalid_server', message: check.error });
      return;
    }
    writeSettings(context.settingsPath, check.server);
    const reachable = await probe(check.server);
    sendJson(response, 200, {
      configured: true,
      server: check.server,
      mode: check.mode,
      reachable: reachable.ok,
      message: reachable.message,
    });
    return;
  }
  if (url.pathname === '/client/reconnect' && request.method === 'POST') {
    const shell = shellStatus(context.settingsPath);
    if (!shell.configured) {
      sendJson(response, 409, { ...shell, reachable: false, message: 'No accounting server is saved.' });
      return;
    }
    const reachable = await probe(shell.server);
    sendJson(response, 200, {
      ...shell,
      reachable: reachable.ok,
      message: reachable.message,
    });
    return;
  }
  if (url.pathname.startsWith('/client/')) {
    response.writeHead(404, { 'cache-control': 'private, no-store' });
    response.end();
    return;
  }
  if (isApi(url.pathname)) {
    const length = Number(request.headers['content-length'] || 0);
    if (Number.isFinite(length) && length > MAX_PROXY_BYTES) {
      response.writeHead(413, { 'cache-control': 'private, no-store' });
      response.end();
      return;
    }
    const shell = shellStatus(context.settingsPath);
    if (!shell.configured || !shell.server) {
      sendJson(response, 503, {
        error: 'server_not_configured',
        message: 'Choose the accounting server before signing in.',
      });
      return;
    }
    await proxy(request, response, shell.server, url);
    return;
  }
  serveFile(request, response, context.webRoot, url.pathname);
}

function probe(server) {
  return new Promise((resolve) => {
    let target;
    try {
      target = new URL('/health', server);
    } catch {
      resolve({ ok: false, message: 'The saved server address is not valid.' });
      return;
    }
    const lib = target.protocol === 'https:' ? https : http;
    const req = lib.request(target, { method: 'GET', timeout: 4000 }, (incoming) => {
      incoming.resume();
      resolve({
        ok: incoming.statusCode === 200,
        message: incoming.statusCode === 200
          ? 'Connected'
          : `The server answered ${incoming.statusCode}.`,
      });
    });
    req.on('timeout', () => {
      req.destroy();
      resolve({ ok: false, message: 'The server did not answer in time.' });
    });
    req.on('error', () => {
      resolve({ ok: false, message: 'The server could not be reached.' });
    });
    req.end();
  });
}

function proxy(request, response, server, url) {
  return new Promise((resolve) => {
    const target = new URL(`${url.pathname}${url.search}`, server);
    const lib = target.protocol === 'https:' ? https : http;
    const headers = {};
    for (const [name, value] of Object.entries(request.headers)) {
      if (!HOP.has(name.toLowerCase())) {
        headers[name] = value;
      }
    }
    const outgoing = lib.request(
      target,
      { method: request.method, headers, timeout: 60000 },
      (incoming) => {
        const responseHeaders = {};
        for (const [name, value] of Object.entries(incoming.headers)) {
          if (!HOP.has(name.toLowerCase()) && name.toLowerCase() !== 'cache-control') {
            responseHeaders[name] = value;
          }
        }
        responseHeaders['cache-control'] = 'private, no-store';
        response.writeHead(incoming.statusCode || 502, responseHeaders);
        incoming.pipe(response);
        incoming.on('end', resolve);
      },
    );
    outgoing.on('timeout', () => {
      outgoing.destroy();
      if (!response.headersSent) {
        response.writeHead(504, {
          'content-type': 'text/plain; charset=utf-8',
          'cache-control': 'private, no-store',
        });
      }
      response.end('The accounting server did not answer in time.');
      resolve();
    });
    outgoing.on('error', () => {
      if (!response.headersSent) {
        response.writeHead(502, {
          'content-type': 'text/plain; charset=utf-8',
          'cache-control': 'private, no-store',
        });
      }
      response.end('The accounting server could not be reached.');
      resolve();
    });
    request.pipe(outgoing);
  });
}

function readBody(request, limit) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    request.on('data', (chunk) => {
      size += chunk.length;
      if (size > limit) {
        reject(new Error('body too large'));
        request.destroy();
        return;
      }
      chunks.push(chunk);
    });
    request.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    request.on('error', reject);
  });
}

function sendJson(response, status, body) {
  const payload = JSON.stringify(body);
  response.writeHead(status, {
    'content-type': 'application/json; charset=utf-8',
    'cache-control': 'private, no-store',
    'content-length': Buffer.byteLength(payload),
  });
  response.end(payload);
}

function serveFile(request, response, webRoot, pathname) {
  if (request.method !== 'GET' && request.method !== 'HEAD') {
    response.writeHead(405, { 'cache-control': 'private, no-store' });
    response.end();
    return;
  }
  const relative = safeRelative(pathname);
  if (relative == null) {
    response.writeHead(403, { 'cache-control': 'private, no-store' });
    response.end();
    return;
  }
  let file = path.resolve(webRoot, relative);
  if (!insideRoot(webRoot, file)) {
    response.writeHead(403, { 'cache-control': 'private, no-store' });
    response.end();
    return;
  }
  if (!fs.existsSync(file) || !fs.statSync(file).isFile()) {
    if (relative.includes('.')) {
      response.writeHead(404, { 'cache-control': 'private, no-store' });
      response.end();
      return;
    }
    file = path.resolve(webRoot, 'index.html');
  }
  if (!insideRoot(webRoot, file) || !fs.existsSync(file)) {
    response.writeHead(404, { 'cache-control': 'private, no-store' });
    response.end();
    return;
  }
  response.writeHead(200, {
    'content-type': contentType(file),
    'x-content-type-options': 'nosniff',
    'referrer-policy': 'no-referrer',
  });
  if (request.method === 'HEAD') {
    response.end();
    return;
  }
  fs.createReadStream(file).pipe(response);
}

function insideRoot(root, file) {
  const relative = path.relative(root, file);
  return relative === '' || (!relative.startsWith('..') && !path.isAbsolute(relative));
}

function safeRelative(pathname) {
  if (pathname.includes('\\') || pathname.includes('\0')) {
    return null;
  }
  const parts = [];
  for (const part of pathname.split('/')) {
    if (part === '' || part === '.') {
      continue;
    }
    if (part === '..' || part.includes(':')) {
      return null;
    }
    parts.push(part);
  }
  if (parts.length === 0) {
    return 'index.html';
  }
  return parts.join(path.sep);
}

function contentType(file) {
  const lower = file.toLowerCase();
  if (lower.endsWith('.html')) return 'text/html; charset=utf-8';
  if (lower.endsWith('.js')) return 'text/javascript; charset=utf-8';
  if (lower.endsWith('.json')) return 'application/json; charset=utf-8';
  if (lower.endsWith('.wasm')) return 'application/wasm';
  if (lower.endsWith('.css')) return 'text/css; charset=utf-8';
  if (lower.endsWith('.png')) return 'image/png';
  if (lower.endsWith('.svg')) return 'image/svg+xml';
  if (lower.endsWith('.ico')) return 'image/x-icon';
  if (lower.endsWith('.woff2')) return 'font/woff2';
  return 'application/octet-stream';
}

module.exports = {
  isApi,
  listen,
  validateServerUrl,
};
