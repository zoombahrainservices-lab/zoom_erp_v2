'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');

const { listen, validateServerUrl } = require('./gateway');

test('remote http and the database port are rejected', () => {
  assert.equal(validateServerUrl('https://books.example').ok, true);
  assert.equal(validateServerUrl('https://books.example').mode, 'remote');
  assert.equal(validateServerUrl('http://127.0.0.1:8080').mode, 'local');
  assert.equal(validateServerUrl('http://books.example').ok, false);
  assert.equal(validateServerUrl('http://127.0.0.1:5432').ok, false);
  assert.equal(validateServerUrl('https://user:secret@books.example').ok, false);
  assert.equal(validateServerUrl('https://books.example/admin').ok, false);
  assert.equal(validateServerUrl('').ok, false);
});

test('an unconfigured client does not call localhost', async () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'zoom-client-'));
  fs.writeFileSync(path.join(root, 'index.html'), '<!doctype html><title>Zoom</title>');
  const settings = path.join(root, 'missing', 'server.json');
  const shell = await listen({ webRoot: root, settingsPath: settings });
  try {
    const status = await getJson(shell.origin, '/client/settings');
    assert.equal(status.status, 200);
    assert.equal(status.body.configured, false);
    const health = await getJson(shell.origin, '/health');
    assert.equal(health.status, 503);
    assert.equal(health.body.error, 'server_not_configured');
    const page = await text(shell.origin, '/');
    assert.equal(page.status, 200);
    assert.match(page.body, /Zoom/);
    const escaped = await text(shell.origin, '/C:/Windows/win.ini');
    assert.equal(escaped.status, 403);
  } finally {
    await shell.close();
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('a packaged server is used when nothing has been saved', async () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'zoom-client-'));
  fs.writeFileSync(path.join(root, 'index.html'), '<!doctype html><title>Zoom</title>');
  const settings = path.join(root, 'missing', 'server.json');
  const upstream = await new Promise((resolve) => {
    const server = http.createServer((request, response) => {
      response.writeHead(200, { 'content-type': 'application/json' });
      response.end(JSON.stringify({ status: 'ok', url: request.url }));
    });
    server.listen(0, '127.0.0.1', () => resolve(server));
  });
  const shell = await listen({
    webRoot: root,
    settingsPath: settings,
    defaultServer: `http://127.0.0.1:${upstream.address().port}`,
  });
  try {
    const status = await getJson(shell.origin, '/client/settings');
    assert.equal(status.body.configured, true);
    assert.equal(status.body.mode, 'local');
    assert.equal(fs.existsSync(settings), false);
    const health = await getJson(shell.origin, '/health');
    assert.equal(health.status, 200);
    assert.equal(health.body.status, 'ok');
  } finally {
    await shell.close();
    await new Promise((resolve) => upstream.close(resolve));
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('a saved server is explicit and reconnect reports a lost connection', async () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'zoom-client-'));
  fs.writeFileSync(path.join(root, 'index.html'), '<!doctype html><title>Zoom</title>');
  const settings = path.join(root, 'server.json');
  const upstream = await new Promise((resolve) => {
    const server = http.createServer((request, response) => {
      const remote = request.headers['x-zoom-access'];
      response.writeHead(request.url === '/health' ? 200 : 401, {
        'content-type': 'application/json',
      });
      response.end(JSON.stringify({
        status: request.url === '/health' ? 'ok' : 'denied',
        sawRemoteHeader: remote || null,
      }));
    });
    server.listen(0, '127.0.0.1', () => resolve(server));
  });
  const upstreamPort = upstream.address().port;
  const shell = await listen({ webRoot: root, settingsPath: settings });
  const jar = {};
  try {
    await getJson(shell.origin, '/client/identity', {}, jar);
    const saved = await postJson(shell.origin, '/client/settings', {
      server: `http://127.0.0.1:${upstreamPort}`,
    }, jar);
    assert.equal(saved.body.configured, true);
    assert.equal(saved.body.mode, 'local');
    assert.equal(saved.body.reachable, true);
    const stored = JSON.parse(fs.readFileSync(settings, 'utf8'));
    assert.equal(stored.server, `http://127.0.0.1:${upstreamPort}`);
    assert.equal(stored.password, undefined);

    const health = await getJson(shell.origin, '/health', {
      'x-zoom-access': 'local',
    });
    assert.equal(health.status, 200);
    assert.equal(health.body.sawRemoteHeader, 'local');

    await new Promise((resolve) => upstream.close(resolve));
    const again = await postJson(shell.origin, '/client/reconnect', {}, jar);
    assert.equal(again.body.server, `http://127.0.0.1:${upstreamPort}`);
    assert.equal(again.body.reachable, false);
  } finally {
    await shell.close();
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('recovery stays with one server and user and rejects another site', async () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'zoom-client-'));
  fs.writeFileSync(path.join(root, 'index.html'), '<!doctype html><title>Zoom</title>');
  const shell = await listen({
    webRoot: root,
    settingsPath: path.join(root, 'server.json'),
    recoveryPath: path.join(root, 'recovery.json'),
    instancePath: path.join(root, 'instance.json'),
  });
  const jar = {};
  try {
    const blocked = await request(shell.origin, '/client/settings', 'POST', JSON.stringify({
      server: 'http://127.0.0.1:8080',
    }), {
      'content-type': 'application/json',
      origin: 'https://evil.example',
      'sec-fetch-site': 'cross-site',
    }, jar);
    assert.equal(blocked.status, 403);
    await getJson(shell.origin, '/client/identity', {}, jar);
    const saved = await request(shell.origin, '/client/recovery', 'PUT', JSON.stringify({
      server: 'http://127.0.0.1:8080',
      username: 'ada',
      records: [{ company_id: 'c1', action: 'create_invoice', key: 'abc', fingerprint: 'ffff', uncertain: true }],
    }), { 'content-type': 'application/json' }, jar);
    assert.equal(saved.status, 200);
    const own = await getJson(
      shell.origin,
      '/client/recovery?server=http://127.0.0.1:8080&username=ada',
      {},
      jar,
    );
    assert.equal(own.body.records[0].key, 'abc');
    const other = await getJson(
      shell.origin,
      '/client/recovery?server=https://books.example&username=ada',
      {},
      jar,
    );
    assert.equal(other.body.records.length, 0);
    const occupant = http.createServer((_request, response) => {
      response.end('not-zoom');
    });
    await new Promise((resolve) => occupant.listen(0, '127.0.0.1', resolve));
    const occupied = occupant.address().port;
    const second = await listen({
      webRoot: root,
      settingsPath: path.join(root, 'server.json'),
      instancePath: path.join(root, 'instance.json'),
      preferredPort: occupied,
    });
    assert.notEqual(second.port, occupied);
    await second.close();
    await new Promise((resolve) => occupant.close(resolve));
  } finally {
    await shell.close();
    fs.rmSync(root, { recursive: true, force: true });
  }
});

function getJson(origin, pathname, headers, jar) {
  return request(origin, pathname, 'GET', null, headers, jar);
}

function postJson(origin, pathname, body, jar) {
  return request(origin, pathname, 'POST', JSON.stringify(body), {
    'content-type': 'application/json',
  }, jar);
}

function text(origin, pathname) {
  return request(origin, pathname, 'GET');
}

function request(origin, pathname, method, body, headers, jar) {
  return new Promise((resolve, reject) => {
    const sent = { ...(headers || {}) };
    if (jar && jar.cookie) {
      sent.cookie = jar.cookie;
    }
    const req = http.request(
      `${origin}${pathname}`,
      { method, headers: sent },
      (response) => {
        const setCookie = response.headers['set-cookie'];
        if (jar && setCookie) {
          const match = String(setCookie).match(/zoom_shell=[^;]+/);
          if (match) jar.cookie = match[0];
        }
        const chunks = [];
        response.on('data', (chunk) => chunks.push(chunk));
        response.on('end', () => {
          const raw = Buffer.concat(chunks).toString('utf8');
          let parsed = raw;
          try {
            parsed = JSON.parse(raw);
          } catch {
            parsed = raw;
          }
          resolve({ status: response.statusCode, body: parsed });
        });
      },
    );
    req.on('error', reject);
    if (body) req.write(body);
    req.end();
  });
}
