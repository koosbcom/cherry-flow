// Tests the page's order polling (the block between the watch-order markers in index.html) with a fake fetch.
// Run from this folder: node --test watch_order_test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const page = readFileSync(new URL('./index.html', import.meta.url), 'utf8');
const block = page.match(/\/\/ watch-order:begin\n([\s\S]*?)\/\/ watch-order:end/);
assert.ok(block, 'index.html has the watch-order block');
const watchOrder = new Function(`${block[1]}; return watchOrder;`)();

function replies(...steps) {
  const urls = [];
  const fetch = async (url) => {
    urls.push(url);
    const step = steps.shift();
    if (step instanceof Error) throw step;
    return { ok: step.status === 200, status: step.status, json: async () => step.body };
  };
  return { fetch, urls };
}

const noWait = async () => {};

test('a transient 404 is retried and the paid status is shown', async () => {
  const { fetch, urls } = replies({ status: 404, body: { error: 'no such order' } }, { status: 200, body: { status: 'paid' } });
  const shown = [];
  const final = await watchOrder('o-1', (text) => shown.push(text), { fetch, wait: noWait });
  assert.equal(final, 'paid');
  assert.deepEqual(urls, ['/api/orders/o-1', '/api/orders/o-1']);
  assert.deepEqual(shown, ['Pedido o-1: paid']);
});

test('network errors and replies without a status never show undefined', async () => {
  const { fetch } = replies(
    new TypeError('Failed to fetch'), { status: 200, body: {} }, { status: 503, body: { error: 'x' } },
    { status: 200, body: { status: 'queued' } }, { status: 200, body: { status: 'payment_declined' } },
  );
  const shown = [];
  const final = await watchOrder('o-2', (text) => shown.push(text), { fetch, wait: noWait });
  assert.equal(final, 'payment_declined');
  assert.deepEqual(shown, ['Pedido o-2: queued', 'Pedido o-2: payment_declined']);
  assert.ok(shown.every((text) => !text.includes('undefined')));
});

test('it gives up after its tries with a plain message', async () => {
  const steps = Array.from({ length: 5 }, () => ({ status: 200, body: { status: 'queued' } }));
  const { fetch, urls } = replies(...steps);
  const shown = [];
  const final = await watchOrder('o-3', (text) => shown.push(text), { fetch, wait: noWait, tries: 5 });
  assert.equal(final, null);
  assert.equal(urls.length, 5);
  assert.equal(shown.at(-1), 'Pedido o-3: ainda em processamento; recarregue mais tarde.');
});
