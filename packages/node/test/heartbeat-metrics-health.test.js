import { test, beforeEach } from 'node:test';
import assert from 'node:assert/strict';
import * as runtime from '../src/runtime.js';
import { buildPayload, sendOnce } from '../src/heartbeat.js';
import { normalize, payload, endpoint, pushOnce } from '../src/metrics.js';
import { handle } from '../src/health.js';
import { scriptedTransport } from './helpers.js';

const env = {
  HEARTBEAT_ENDPOINT: 'http://172.20.1.1:4000/api/internal/heartbeat',
  HEARTBEAT_TOKEN: 'hb',
  HEARTBEAT_PROJECT_SLUG: 'shop',
  SERVER_NAME: 'server1',
  VM_NAME: 'shop-1',
};

beforeEach(() => runtime.reset());

test('heartbeat payload: base fields, no drain_safe unless draining', () => {
  assert.deepEqual(buildPayload(env), {
    project_slug: 'shop',
    server_name: 'server1',
    vm_name: 'shop-1',
    placement_name: 'default',
    health: 'ok',
    draining: false,
  });
});

test('probes: migrations, draining + drain_safe, liveness extras; broken probes fail soft', () => {
  runtime.registerMigrationsPending(() => 2);
  runtime.registerDraining(() => true);
  runtime.registerDrainSafe(() => { throw new Error('x'); });
  runtime.registerLiveness(() => ({ queue: 'ok' }));
  const p = buildPayload(env);
  assert.equal(p.migrations_pending, 2);
  assert.equal(p.draining, true);
  assert.equal(p.drain_safe, false);
  assert.equal(p.queue, 'ok');
  runtime.registerMigrationsPending(() => 'nope');
  assert.equal('migrations_pending' in buildPayload(env), false);
});

test('heartbeat sends once with the bearer; no-op when unset', async () => {
  const t = scriptedTransport([{ status: 202, body: '' }]);
  assert.equal(await sendOnce({ env, transport: t }), true);
  assert.equal(t.calls[0].headers.Authorization, 'Bearer hb');
  assert.equal(JSON.parse(t.calls[0].body).project_slug, 'shop');
  assert.equal(await sendOnce({ env: {}, transport: t }), false);
  assert.equal(t.calls.length, 1);
  assert.equal(await sendOnce({ env, transport: scriptedTransport([new Error('x')]) }), false);
});

test('metrics: normalize drops invalid rows, payload v1, derived endpoint', () => {
  const rows = normalize([
    { name: 'a', kind: 'gauge', value: '3', labels: { q: 1 }, unit: 'B', scope: 'vm' },
    { name: '', kind: 'gauge', value: 1 },
    { name: 'b', kind: 'counter', value: 'x' },
    'junk',
  ]);
  assert.deepEqual(rows, [{ name: 'a', kind: 'gauge', value: 3, labels: { q: '1' }, unit: 'B', scope: 'vm' }]);
  const p = payload([]);
  assert.equal(p.v, 1);
  assert.match(p.collected_at, /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?Z$/);
  assert.equal(endpoint(env), 'http://172.20.1.1:4000/api/internal/metrics');
  assert.equal(endpoint({ ...env, METRICS_ENDPOINT: 'https://m/x' }), 'https://m/x');
  assert.equal(endpoint({}), null);
});

test('metrics push includes node memory and registered collectors; broken collector skipped', async () => {
  runtime.registerCollector(() => [{ name: 'jobs_waiting', kind: 'gauge', value: 4 }]);
  runtime.registerCollector(() => { throw new Error('x'); });
  const t = scriptedTransport([{ status: 200, body: '' }]);
  assert.equal(await pushOnce({ env, transport: t }), true);
  const names = JSON.parse(t.calls[0].body).metrics.map((m) => m.name);
  assert.ok(names.includes('node_memory_rss_bytes'));
  assert.ok(names.includes('jobs_waiting'));
  assert.equal(await pushOnce({ env: {}, transport: t }), false);
});

test('health is DB-free and names the project', () => {
  assert.deepEqual(handle(env), { status: 200, body: { status: 'ok', project: 'shop', server: 'server1' } });
});
