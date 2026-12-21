import { test } from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { Bootstrap, BOOTSTRAPPED_ENV } from '../src/bootstrap.js';
import { tempDir, writeFile, scriptedTransport } from './helpers.js';

function setup({ token = 'tok', endpoint = 'http://172.20.1.1:4000', fallback } = {}) {
  const dir = tempDir();
  const opts = {
    tokenPath: token === null ? `${dir}/none` : writeFile(dir, 'boot-token', token + '\n'),
    endpointPath: endpoint === null ? `${dir}/none2` : writeFile(dir, 'endpoint', endpoint),
    fallbackPath: fallback === undefined ? `${dir}/fallback` : writeFile(dir, 'fallback', fallback),
    sleeps: [],
    env: {},
  };
  opts.sleep = async (s) => opts.sleeps.push(s);
  return opts;
}

const ok = (bundle) => ({ status: 200, body: JSON.stringify({ bundle }) });

test('no boot token: inactive, nothing sent', async () => {
  const o = setup({ token: null });
  const t = scriptedTransport([ok({ A: '1' })]);
  assert.equal(await new Bootstrap({ ...o, transport: t }).apply(), null);
  assert.equal(t.calls.length, 0);
});

test('token but no endpoint: inactive', async () => {
  const o = setup({ endpoint: null });
  const t = scriptedTransport([ok({ A: '1' })]);
  assert.equal(await new Bootstrap({ ...o, transport: t }).apply(), null);
});

test('applies the bundle to env with the bearer token, sets the marker', async () => {
  const o = setup();
  const t = scriptedTransport([ok({ DB_PASSWORD: 's3cret', N: 5 })]);
  const bundle = await new Bootstrap({ ...o, transport: t }).apply();
  assert.deepEqual(bundle, { DB_PASSWORD: 's3cret', N: 5 });
  assert.equal(o.env.DB_PASSWORD, 's3cret');
  assert.equal(o.env.N, '5');
  assert.equal(o.env[BOOTSTRAPPED_ENV], '1');
  assert.equal(t.calls[0].url, 'http://172.20.1.1:4000/api/internal/secrets/bundle');
  assert.equal(t.calls[0].headers.Authorization, 'Bearer tok');
});

test('OPS_CENTER_URL env wins over the endpoint file', async () => {
  const o = setup();
  o.env.OPS_CENTER_URL = 'https://ops.example.com/';
  const t = scriptedTransport([ok({ A: '1' })]);
  await new Bootstrap({ ...o, transport: t }).apply();
  assert.equal(t.calls[0].url, 'https://ops.example.com/api/internal/secrets/bundle');
});

test('already bootstrapped by a parent: skip with {}', async () => {
  const o = setup();
  o.env[BOOTSTRAPPED_ENV] = '1';
  const t = scriptedTransport([ok({ A: '1' })]);
  assert.deepEqual(await new Bootstrap({ ...o, transport: t }).apply(), {});
  assert.equal(t.calls.length, 0);
});

test('retries on the ladder, then succeeds', async () => {
  const o = setup();
  const t = scriptedTransport([new Error('down'), { status: 503, body: '' }, ok({ A: '1' })]);
  assert.deepEqual(await new Bootstrap({ ...o, transport: t }).apply(), { A: '1' });
  assert.deepEqual(o.sleeps, [1, 3]);
});

test('all attempts fail: one-shot fallback is applied, then deleted', async () => {
  const o = setup({ fallback: JSON.stringify({ bundle: { A: 'fb' } }) });
  const t = scriptedTransport([new Error('down')]);
  assert.deepEqual(await new Bootstrap({ ...o, transport: t, retry: [1, 1] }).apply(), { A: 'fb' });
  assert.equal(o.env.A, 'fb');
  assert.equal(existsSync(o.fallbackPath), false);
});

test('malformed fallback is kept and boot fails closed', async () => {
  const o = setup({ fallback: 'not json' });
  const t = scriptedTransport([new Error('down')]);
  await assert.rejects(new Bootstrap({ ...o, transport: t, retry: [] }).apply(), /refusing to boot/);
  assert.equal(existsSync(o.fallbackPath), true);
});

test('live success deletes a stale fallback unread', async () => {
  const o = setup({ fallback: JSON.stringify({ bundle: { A: 'old' } }) });
  const t = scriptedTransport([ok({ A: 'new' })]);
  await new Bootstrap({ ...o, transport: t }).apply();
  assert.equal(o.env.A, 'new');
  assert.equal(existsSync(o.fallbackPath), false);
});

test('a plain-http hostname endpoint is refused before sending', async () => {
  const o = setup({ endpoint: 'http://ops.example.com' });
  const t = scriptedTransport([ok({ A: '1' })]);
  await assert.rejects(new Bootstrap({ ...o, transport: t }).apply(), /refusing to boot/);
  assert.equal(t.calls.length, 0);
});
