import {test} from 'node:test';
import assert from 'node:assert/strict';
import {EconomicsClient, parseError} from '../dist/ixway-economics.js';

test('preserves pending receipts, quote headers and typed payload without retry', async () => {
  const original = globalThis.fetch;
  const calls = [];
  globalThis.fetch = async (url, options) => {
    calls.push({url, options});
    return new Response(JSON.stringify({data: {state: 'pending_or_unavailable', cost: {amount: null}}}), {status: 202, headers: {'x-ixway-request-id': 'r1'}});
  };
  try {
    const client = new EconomicsClient('https://ixway.example', 'ixk_fixture');
    const result = await client.receipt('r1', 'signed-reference');
    assert.equal(result.status, 202);
    assert.equal(result.data.cost.amount, null);
    assert.equal(calls[0].options.headers['x-ixway-receipt-token'], 'signed-reference');
    await client.evaluate({model: 'jev-1.13.0', questions: {}}, 'ticket', '0.01');
    assert.equal(calls[1].options.headers['x-ixway-quote'], 'ticket');
    assert.equal(calls[1].options.redirect, 'error');
    globalThis.fetch = async () => { throw new Error('unknown outcome'); };
    await assert.rejects(client.evaluate({}), /unknown outcome/);
  } finally { globalThis.fetch = original; }
});

test('a refusal carries the parsed envelope and a success carries none', async () => {
  const original = globalThis.fetch;
  globalThis.fetch = async (url) => url.endsWith('/v1/ixway/quotes')
    ? new Response(JSON.stringify({error: {type: 'invalid_request', message: 'Unknown dialect.', details: {fields: {dialect: ['is unknown']}}}}), {status: 422})
    : new Response(JSON.stringify({data: []}), {status: 200});
  try {
    const client = new EconomicsClient('https://ixway.example', 'ixk_fixture');
    const refused = await client.quote({request: {}});
    assert.equal(refused.status, 422);
    assert.deepEqual(refused.error, {type: 'invalid_request', message: 'Unknown dialect.', details: {fields: {dialect: ['is unknown']}}});
    assert.equal((await client.models()).error, null);
  } finally { globalThis.fetch = original; }
});

test('parseError reads the envelope, the old bare code, and nothing else', () => {
  assert.deepEqual(parseError({error: 'unauthorized'}), {type: 'unauthorized', message: null, details: {}});
  assert.deepEqual(parseError({error: {type: 'conflict', message: 7}}), {type: 'conflict', message: null, details: {}});
  assert.equal(parseError({data: {}}), null);
  assert.equal(parseError(null), null);
});

test('rejects endpoints with credentials, paths or missing keys', () => {
  for (const endpoint of ['https://user:password@host', 'https://host/v1', 'file:///tmp/key', 'http://ixway.example', 'http://8.8.8.8:4003', 'http://172.32.0.1:4003'])
    assert.throws(() => new EconomicsClient(endpoint, 'ixk_fixture'));
  assert.throws(() => new EconomicsClient('https://host', ''));
});

test('allows plain HTTP for loopback and private-network hosts', () => {
  for (const endpoint of ['http://localhost:4003', 'http://127.0.0.1:4003', 'http://[::1]:4003', 'http://10.0.0.5:4003', 'http://172.16.0.9:4003', 'http://172.31.255.1:4003', 'http://192.168.1.5:4003', 'http://169.254.1.1:4003', 'http://[fd12::1]:4003', 'http://[fe80::1]:4003', 'http://nas:4003', 'http://ixway.local:4003', 'http://box.lan:4003', 'http://svc.internal:4003', 'http://x.home.arpa:4003'])
    new EconomicsClient(endpoint, 'ixk_fixture');
});
