// Viewer-request function for https://<id>.<preview domain> (CloudFront Functions, cloudfront-js-2.0).
// The KeyValueStore maps id -> {"mode":"link"|"emails","exp":<epoch seconds>} and holds the HMAC key under "__hmac".
// Unknown id: 404. Link mode: pass. Emails mode: needs cookie cf_preview = hex HMAC-SHA256(key, "<id>|<exp>") before exp,
// else 302 to /_cherry/login. /_cherry/* passes for a known id; in emails mode it carries the id in x-cherry-id,
// because the gate's function URL cannot see the viewer's Host. Any x-cherry-id the viewer sent is dropped first.
// While the builder checks a deploy, the entry also holds "probe" (random, per build) and, for a new link,
// mode "building": a request whose x-cherry-probe equals it passes, with the header removed; "building" is 404 to
// anyone else. Any x-cherry-probe is removed before a request reaches an origin.
// The id is a bearer secret, so nothing here logs.
// shared-edge.json inlines this file as FunctionCode; edge_template_test.py keeps the two equal.
import cf from 'cloudfront';
import crypto from 'crypto';

const kvs = cf.kvs();
const ID_PATTERN = /^[a-z0-9][a-z0-9-]{0,62}$/;

function generated(statusCode, statusDescription, extraHeaders) {
  const headers = {
    'x-robots-tag': { value: 'noindex' },
    'cache-control': { value: 'no-store' },
  };
  for (const name in extraHeaders) headers[name] = extraHeaders[name];
  return { statusCode: statusCode, statusDescription: statusDescription, headers: headers };
}

function notFound() {
  return generated(404, 'Not Found', { 'content-type': { value: 'text/plain' } });
}

function toLogin() {
  return generated(302, 'Found', { location: { value: '/_cherry/login' } });
}

async function lookup(key) {
  try {
    return await kvs.get(key);
  } catch (e) {
    return null;
  }
}

function sameText(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string' || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

async function handler(event) {
  const request = event.request;
  delete request.headers['x-cherry-id'];
  const probe = request.headers['x-cherry-probe'] ? request.headers['x-cherry-probe'].value : '';
  delete request.headers['x-cherry-probe'];
  const host = request.headers.host ? request.headers.host.value.toLowerCase() : '';
  const id = host.split('.')[0];
  if (host.indexOf('.') < 0 || !ID_PATTERN.test(id)) return notFound();

  const raw = await lookup(id);
  if (raw === null) return notFound();
  let entry;
  try {
    entry = JSON.parse(raw);
  } catch (e) {
    return notFound();
  }
  if (!entry) return notFound();
  if (typeof entry.probe === 'string' && entry.probe.length > 0 && sameText(probe, entry.probe)) return request;
  if (typeof entry.exp !== 'number' || entry.mode === 'building') return notFound();

  if (entry.mode === 'link') return request;
  if (entry.mode !== 'emails') return notFound();
  if (request.uri.startsWith('/_cherry/')) {
    request.headers['x-cherry-id'] = { value: id };
    return request;
  }

  const now = Math.floor(Date.now() / 1000);
  const cookie = request.cookies && request.cookies.cf_preview ? request.cookies.cf_preview.value : '';
  if (!cookie || now >= entry.exp) return toLogin();
  const key = await lookup('__hmac');
  if (!key) return toLogin();
  const expected = crypto.createHmac('sha256', key).update(id + '|' + entry.exp).digest('hex');
  return sameText(cookie, expected) ? request : toLogin();
}
