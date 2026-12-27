// Runs viewer.js (a CloudFront Function, cloudfront-js-2.0) under Node with a fake KeyValueStore and a fixed clock.
// The function file has no exports, so the test strips its two runtime imports and evaluates the rest.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createHmac } from 'node:crypto';
import * as nodeCrypto from 'node:crypto';

const here = new URL('.', import.meta.url);
const source = readFileSync(new URL('viewer.js', here), 'utf8');
const vector = JSON.parse(readFileSync(new URL('cookie_vector.json', here), 'utf8'));

const domain = 'preview.example.test';
const linkId = 'h3k8w2p7q9z4m6x1c5v0b8n2r7t4y9u3';
const missingId = 'a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6';

// Builds the handler with the given KVS contents and clock (seconds since epoch).
function load(store, nowSeconds) {
  const body = source.replace(/^import .* from '(cloudfront|crypto)';$/gm, '');
  assert.notEqual(body, source, 'viewer.js should import cloudfront and crypto');
  const cf = {
    kvs: () => ({
      async get(key) {
        if (!Object.hasOwn(store, key)) throw new Error('Key not found');
        return store[key];
      },
    }),
  };
  const FakeDate = { now: () => nowSeconds * 1000 };
  const factory = new Function('cf', 'crypto', 'Date', `${body}\nreturn handler;`);
  return factory(cf, nodeCrypto, FakeDate);
}

function request(id, uri = '/', cookies = {}) {
  const host = id === null ? domain : `${id}.${domain}`;
  const cookieMap = {};
  for (const [name, value] of Object.entries(cookies)) cookieMap[name] = { value };
  return {
    version: '1.0',
    context: { eventType: 'viewer-request' },
    viewer: { ip: '192.0.2.10' },
    request: { method: 'GET', uri, querystring: {}, headers: { host: { value: host } }, cookies: cookieMap },
  };
}

function baseStore() {
  return {
    __hmac: vector.key,
    [linkId]: JSON.stringify({ mode: 'link', exp: vector.exp }),
    [vector.id]: JSON.stringify({ mode: 'emails', exp: vector.exp }),
  };
}

const beforeExp = vector.exp - 3600;
const afterExp = vector.exp + 1;

function isPassThrough(result) {
  return result && result.statusCode === undefined && typeof result.uri === 'string';
}

test('cookie_vector.json holds HMAC-SHA256(id|exp) under its key', () => {
  const expected = createHmac('sha256', vector.key).update(`${vector.id}|${vector.exp}`).digest('hex');
  assert.equal(vector.cookie, expected);
});

test('an id missing from the store gets 404', async () => {
  const handler = load(baseStore(), beforeExp);
  const result = await handler(request(missingId));
  assert.equal(result.statusCode, 404);
});

test('a host without an id label gets 404', async () => {
  const handler = load(baseStore(), beforeExp);
  assert.equal((await handler(request(null))).statusCode, 404);
});

test('the __hmac key can never be looked up as an id', async () => {
  const handler = load(baseStore(), beforeExp);
  assert.equal((await handler(request('__hmac'))).statusCode, 404);
});

test('a malformed store entry gets 404', async () => {
  const store = baseStore();
  store[missingId] = 'not json';
  const handler = load(store, beforeExp);
  assert.equal((await handler(request(missingId))).statusCode, 404);
});

test('link mode passes the request through untouched', async () => {
  const handler = load(baseStore(), beforeExp);
  const event = request(linkId, '/dashboard');
  const result = await handler(event);
  assert.ok(isPassThrough(result));
  assert.equal(result.uri, '/dashboard');
  assert.equal(result.headers.host.value, `${linkId}.${domain}`);
});

test('emails mode without the cookie redirects to /_cherry/login', async () => {
  const handler = load(baseStore(), beforeExp);
  const result = await handler(request(vector.id, '/dashboard'));
  assert.equal(result.statusCode, 302);
  assert.equal(result.headers.location.value, '/_cherry/login');
});

test('the cookie from cookie_vector.json is accepted before exp', async () => {
  const handler = load(baseStore(), beforeExp);
  const result = await handler(request(vector.id, '/dashboard', { cf_preview: vector.cookie }));
  assert.ok(isPassThrough(result));
});

test('the same cookie is refused once exp has passed', async () => {
  const handler = load(baseStore(), afterExp);
  const result = await handler(request(vector.id, '/dashboard', { cf_preview: vector.cookie }));
  assert.equal(result.statusCode, 302);
  assert.equal(result.headers.location.value, '/_cherry/login');
});

test('a cookie signed for another id is refused', async () => {
  const handler = load(baseStore(), beforeExp);
  const other = createHmac('sha256', vector.key).update(`${linkId}|${vector.exp}`).digest('hex');
  const result = await handler(request(vector.id, '/', { cf_preview: other }));
  assert.equal(result.statusCode, 302);
});

test('emails mode refuses every cookie when __hmac is missing', async () => {
  const store = baseStore();
  delete store.__hmac;
  const handler = load(store, beforeExp);
  const result = await handler(request(vector.id, '/', { cf_preview: vector.cookie }));
  assert.equal(result.statusCode, 302);
});

test('/_cherry/login passes without the cookie in emails mode', async () => {
  const handler = load(baseStore(), beforeExp);
  const result = await handler(request(vector.id, '/_cherry/login'));
  assert.ok(isPassThrough(result));
});

test('other /_cherry/ paths pass too', async () => {
  const handler = load(baseStore(), beforeExp);
  assert.ok(isPassThrough(await handler(request(vector.id, '/_cherry/verify'))));
});

test('a /_cherry/ path on a missing id still gets 404', async () => {
  const handler = load(baseStore(), beforeExp);
  assert.equal((await handler(request(missingId, '/_cherry/login'))).statusCode, 404);
});

test('responses the function makes carry noindex and no-store', async () => {
  const handler = load(baseStore(), beforeExp);
  for (const result of [await handler(request(missingId)), await handler(request(vector.id))]) {
    assert.equal(result.headers['x-robots-tag'].value, 'noindex');
    assert.equal(result.headers['cache-control'].value, 'no-store');
  }
});

test('viewer.js never logs (the id is a bearer secret)', () => {
  assert.doesNotMatch(source, /console\./);
});

// CF-624: CloudFront cannot forward Host to the gate's function URL, so the function names the id in x-cherry-id.
test('/_cherry/ paths in emails mode carry the id to the gate in x-cherry-id', async () => {
  const handler = load(baseStore(), beforeExp);
  const result = await handler(request(vector.id, '/_cherry/login'));
  assert.ok(isPassThrough(result));
  assert.equal(result.headers['x-cherry-id'].value, vector.id);
});

test('an x-cherry-id sent by the viewer never reaches an origin', async () => {
  const handler = load(baseStore(), beforeExp);
  const forged = (id, uri, cookies) => {
    const event = request(id, uri, cookies);
    event.request.headers['x-cherry-id'] = { value: 'forged' };
    return event;
  };
  const link = await handler(forged(linkId, '/_cherry/login'));
  assert.ok(isPassThrough(link));
  assert.equal(link.headers['x-cherry-id'], undefined);
  const app = await handler(forged(vector.id, '/', { cf_preview: vector.cookie }));
  assert.ok(isPassThrough(app));
  assert.equal(app.headers['x-cherry-id'], undefined);
  const gate = await handler(forged(vector.id, '/_cherry/login'));
  assert.equal(gate.headers['x-cherry-id'].value, vector.id);
});

// CF-629: the builder checks a new or redeployed link before it is published, with a random probe on the entry.
const probe = 'p7Rk2_q9Zx4mW6c1V5b8N2t4Y9u3HsLd';
const buildingId = 'b4u1l2d3i4n5g6i7d8b9u0i1l2d3i4n5';

function withProbe(id, uri, value, cookies) {
  const event = request(id, uri, cookies);
  if (value !== undefined) event.request.headers['x-cherry-probe'] = { value };
  return event;
}

function probeStore() {
  const store = baseStore();
  store[buildingId] = JSON.stringify({ mode: 'building', exp: vector.exp, probe });
  store[linkId] = JSON.stringify({ mode: 'link', exp: vector.exp, probe });
  store[vector.id] = JSON.stringify({ mode: 'emails', exp: vector.exp, probe });
  return store;
}

test('a building link passes only the request carrying its probe, without the header', async () => {
  const handler = load(probeStore(), beforeExp);
  const result = await handler(withProbe(buildingId, '/api/health', probe));
  assert.ok(isPassThrough(result));
  assert.equal(result.headers['x-cherry-probe'], undefined);
});

test('a building link is 404 without the probe or with another one', async () => {
  const handler = load(probeStore(), beforeExp);
  assert.equal((await handler(withProbe(buildingId, '/api/health'))).statusCode, 404);
  assert.equal((await handler(withProbe(buildingId, '/api/health', probe.slice(0, -1) + 'x'))).statusCode, 404);
  assert.equal((await handler(withProbe(buildingId, '/api/health', ''))).statusCode, 404);
  assert.equal((await handler(withProbe(buildingId, '/_cherry/login'))).statusCode, 404);
});

test('a building entry without a probe is 404 even to a request with the header', async () => {
  const store = baseStore();
  store[buildingId] = JSON.stringify({ mode: 'building', exp: vector.exp });
  const handler = load(store, beforeExp);
  assert.equal((await handler(withProbe(buildingId, '/', ''))).statusCode, 404);
  assert.equal((await handler(withProbe(buildingId, '/', 'anything'))).statusCode, 404);
});

test('an emails link being redeployed lets the probe through without a cookie, and others still log in', async () => {
  const handler = load(probeStore(), beforeExp);
  const probed = await handler(withProbe(vector.id, '/api/health', probe));
  assert.ok(isPassThrough(probed));
  assert.equal(probed.headers['x-cherry-probe'], undefined);
  assert.equal((await handler(withProbe(vector.id, '/api/health', 'wrong'))).statusCode, 302);
  const viewer = await handler(withProbe(vector.id, '/', 'wrong', { cf_preview: vector.cookie }));
  assert.ok(isPassThrough(viewer));
  assert.equal(viewer.headers['x-cherry-probe'], undefined);
});

test('an x-cherry-probe sent by a viewer never reaches an origin', async () => {
  const handler = load(baseStore(), beforeExp);
  const result = await handler(withProbe(linkId, '/', 'forged'));
  assert.ok(isPassThrough(result));
  assert.equal(result.headers['x-cherry-probe'], undefined);
});
