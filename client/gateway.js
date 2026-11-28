'use strict';

const crypto = require('crypto');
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
  'x-forwarded-for',
  'forwarded',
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

function shellStatus(file, fallback) {
  const shell = readSettings(file);
  if (shell.configured) {
    return { configured: true, server: shell.server, mode: shell.mode };
  }
  const preset = validateServerUrl(fallback);
  if (preset.ok) {
    return { configured: true, server: preset.server, mode: preset.mode };
  }
  return {
    configured: false,
    message: shell.message || 'No accounting server is saved. Localhost is not assumed.',
  };
}

function instanceId(file) {
  if (!file) {
    return crypto.randomBytes(16).toString('hex');
  }
  try {
    const parsed = JSON.parse(fs.readFileSync(file, 'utf8'));
    if (parsed && typeof parsed.instance === 'string' && /^[a-f0-9]{32}$/.test(parsed.instance)) {
      return parsed.instance;
    }
  } catch {
    // A missing file gets a new instance id below.
  }
  const instance = crypto.randomBytes(16).toString('hex');
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, `${JSON.stringify({ instance })}\n`);
  return instance;
}

function probeIdentity(port) {
  return new Promise((resolve) => {
    const req = http.get(`http://127.0.0.1:${port}/client/identity`, { timeout: 400 }, (incoming) => {
      const chunks = [];
      incoming.on('data', (chunk) => chunks.push(chunk));
      incoming.on('end', () => {
        try {
          resolve(JSON.parse(Buffer.concat(chunks).toString('utf8')));
        } catch {
          resolve(null);
        }
      });
    });
    req.on('timeout', () => {
      req.destroy();
      resolve(null);
    });
    req.on('error', () => resolve(null));
  });
}

function listen(options) {
  const webRoot = path.resolve(options.webRoot);
  const settingsPath = options.settingsPath;
  const recoveryPath = options.recoveryPath || null;
  const instance = instanceId(options.instancePath);
  const cookie = crypto.randomBytes(32).toString('hex');
  const preferred = Number(options.preferredPort || options.port || 0);

  const start = (port) => new Promise((resolve, reject) => {
    const server = http.createServer((request, response) => {
      const address = server.address();
      const origin = address ? `http://127.0.0.1:${address.port}` : '';
      handle(request, response, {
        webRoot,
        settingsPath,
        defaultServer: options.defaultServer || '',
        recoveryPath,
        instance,
        cookie,
        origin,
      }).catch(() => {
        if (!response.headersSent) {
          response.writeHead(502, {
            'content-type': 'text/plain; charset=utf-8',
            'cache-control': 'private, no-store',
          });
        }
        response.end('The accounting server could not be reached.');
      });
    });
    server.once('error', reject);
    server.listen(port, '127.0.0.1', () => {
      const address = server.address();
      resolve({
        server,
        port: address.port,
        origin: `http://127.0.0.1:${address.port}`,
        instance,
        close() {
          return new Promise((done) => server.close(() => done()));
        },
      });
    });
  });

  return (async () => {
    if (preferred > 0) {
      const occupant = await probeIdentity(preferred);
      if (
        occupant
        && occupant.product === 'zoom-accounting-client'
        && occupant.instance === instance
      ) {
        return {
          port: preferred,
          origin: `http://127.0.0.1:${preferred}`,
          instance,
          attached: true,
          close() {
            return Promise.resolve();
          },
        };
      }
      if (!occupant) {
        try {
          return await start(preferred);
        } catch (error) {
          if (error.code !== 'EADDRINUSE') {
            throw error;
          }
        }
      }
    }
    return start(0);
  })();
}

function cookieValue(request, name) {
  const header = request.headers.cookie || '';
  for (const part of header.split(';')) {
    const [key, ...rest] = part.trim().split('=');
    if (key === name) {
      return rest.join('=');
    }
  }
  return '';
}

function stamp(response, context) {
  response.setHeader(
    'set-cookie',
    `zoom_shell=${context.cookie}; HttpOnly; SameSite=Strict; Path=/`,
  );
}

function mutationAllowed(request, context) {
  if (cookieValue(request, 'zoom_shell') !== context.cookie) {
    return false;
  }
  const origin = request.headers.origin;
  if (origin && origin !== context.origin) {
    return false;
  }
  const site = String(request.headers['sec-fetch-site'] || '');
  return site === '' || site === 'same-origin' || site === 'none';
}

function scopeKey(server, username) {
  return crypto.createHash('sha256').update(`${server}\n${username}`).digest('hex');
}

function readRecovery(file) {
  if (!file) {
    return {};
  }
  try {
    const parsed = JSON.parse(fs.readFileSync(file, 'utf8'));
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed : {};
  } catch {
    return {};
  }
}

function writeRecovery(file, data) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const temporary = `${file}.${process.pid}.tmp`;
  fs.writeFileSync(temporary, `${JSON.stringify(data)}\n`);
  if (fs.existsSync(file)) {
    fs.unlinkSync(file);
  }
  fs.renameSync(temporary, file);
}

function recoveryRecords(body) {
  if (!body || typeof body.server !== 'string' || typeof body.username !== 'string') {
    return null;
  }
  if (body.server.length > 300 || body.username.length > 200 || !Array.isArray(body.records)) {
    return null;
  }
  if (body.records.length > 40) {
    return null;
  }
  const records = [];
  for (const item of body.records) {
    if (!item || typeof item !== 'object') {
      return null;
    }
    records.push({
      server: body.server,
      username: body.username,
      company_id: typeof item.company_id === 'string' ? item.company_id.slice(0, 80) : '',
      action: typeof item.action === 'string' ? item.action.slice(0, 80) : '',
      vertical_id: typeof item.vertical_id === 'string' ? item.vertical_id.slice(0, 80) : null,
      key: typeof item.key === 'string' ? item.key.slice(0, 80) : null,
      document_id: typeof item.document_id === 'string' ? item.document_id.slice(0, 80) : null,
      version: Number.isInteger(item.version) ? item.version : null,
      fingerprint: typeof item.fingerprint === 'string' ? item.fingerprint.slice(0, 80) : null,
      uncertain: item.uncertain === true,
    });
  }
  return { server: body.server, username: body.username, records };
}

async function handle(request, response, context) {
  const url = new URL(request.url, 'http://127.0.0.1');
  stamp(response, context);
  if (url.pathname === '/client/identity' && request.method === 'GET') {
    sendJson(response, 200, { product: 'zoom-accounting-client', instance: context.instance });
    return;
  }
  if (url.pathname === '/client/settings' && request.method === 'GET') {
    sendJson(response, 200, shellStatus(context.settingsPath, context.defaultServer));
    return;
  }
  if (url.pathname === '/client/recovery' && request.method === 'GET') {
    if (!mutationAllowed(request, context) || !context.recoveryPath) {
      sendJson(response, 403, { error: 'recovery_forbidden' });
      return;
    }
    const stored = readRecovery(context.recoveryPath);
    const key = scopeKey(url.searchParams.get('server') || '', url.searchParams.get('username') || '');
    sendJson(response, 200, { records: stored[key] || [] });
    return;
  }
  if (url.pathname === '/client/recovery' && request.method === 'PUT') {
    if (!mutationAllowed(request, context) || !context.recoveryPath) {
      sendJson(response, 403, { error: 'recovery_forbidden' });
      return;
    }
    let decoded = null;
    try {
      decoded = JSON.parse(await readBody(request, 65536) || '{}');
    } catch {
      decoded = null;
    }
    const parsed = recoveryRecords(decoded);
    if (!parsed) {
      sendJson(response, 400, { error: 'invalid_recovery' });
      return;
    }
    const stored = readRecovery(context.recoveryPath);
    stored[scopeKey(parsed.server, parsed.username)] = parsed.records;
    writeRecovery(context.recoveryPath, stored);
    sendJson(response, 200, { saved: parsed.records.length });
    return;
  }
  if (
    (url.pathname === '/client/settings' || url.pathname === '/client/reconnect')
    && request.method === 'POST'
    && !mutationAllowed(request, context)
  ) {
    sendJson(response, 403, { error: 'client_origin_rejected' });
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
    const shell = shellStatus(context.settingsPath, context.defaultServer);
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
    const shell = shellStatus(context.settingsPath, context.defaultServer);
    if (!shell.configured || !shell.server) {
      sendJson(response, 503, {
        error: 'server_not_configured',
        message: 'Choose the accounting server before signing in.',
      });
      return;
    }
    await proxy(request, response, shell.server, url, shell.mode);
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

function proxy(request, response, server, url, mode) {
  return new Promise((resolve) => {
    const target = new URL(`${url.pathname}${url.search}`, server);
    const lib = target.protocol === 'https:' ? https : http;
    const headers = {};
    for (const [name, value] of Object.entries(request.headers)) {
      if (!HOP.has(name.toLowerCase())) {
        headers[name] = value;
      }
    }
    headers['x-zoom-access'] = mode === 'remote' ? 'remote' : 'local';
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
