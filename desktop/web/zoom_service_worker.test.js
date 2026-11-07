'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

const source = fs.readFileSync(path.join(__dirname, 'zoom_service_worker.js'), 'utf8');

function load() {
  const handlers = {};
  const cached = [];
  const self = {
    location: { origin: 'http://127.0.0.1:8095' },
    addEventListener(type, handler) {
      handlers[type] = handler;
    },
    skipWaiting() {
      throw new Error('skipWaiting would replace an open page');
    },
  };
  const caches = {
    open() {
      return Promise.resolve({
        put(_request, _response) {
          cached.push(_request.url);
        },
      });
    },
    keys: async () => [],
    match: async () => undefined,
  };
  const fetch = async () => ({
    ok: true,
    clone() {
      return this;
    },
  });
  vm.runInNewContext(source, { self, caches, URL, fetch }, { filename: 'zoom_service_worker.js' });
  return { handlers, cached };
}

function request(url, headers) {
  return { method: 'GET', url, headers: { get: (name) => headers[name.toLowerCase()] || null } };
}

test('the worker caches public assets and leaves private responses to the network', async () => {
  const { handlers, cached } = load();
  assert.equal(typeof handlers.fetch, 'function');
  assert.equal(source.includes('skipWaiting'), false);
  assert.equal(source.includes('clients.claim'), false);
  const seen = [];
  const event = (url, headers = {}) => ({
    request: request(url, headers),
    respondWith(promise) {
      seen.push(url);
      return promise;
    },
  });
  handlers.fetch(event('http://127.0.0.1:8095/main.dart.js'));
  handlers.fetch(event('http://127.0.0.1:8095/companies/1/invoices', { authorization: 'Bearer secret' }));
  handlers.fetch(event('http://127.0.0.1:8095/login'));
  handlers.fetch(event('http://127.0.0.1:8095/session'));
  handlers.fetch(event('http://127.0.0.1:8095/client/recovery'));
  handlers.fetch(event('http://127.0.0.1:8095/companies/1/attachments/1'));
  assert.deepEqual(seen, ['http://127.0.0.1:8095/main.dart.js']);
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.deepEqual(cached, ['http://127.0.0.1:8095/main.dart.js']);
});
