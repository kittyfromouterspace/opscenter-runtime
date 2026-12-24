import { test } from 'node:test';
import assert from 'node:assert/strict';
import { checkin, withCheckin, checkinUrl, errorClass } from '../src/checkin.js';
import * as index from '../src/index.js';
import { scriptedTransport } from './helpers.js';

const env = {
  HEARTBEAT_ENDPOINT: 'https://ops.example.org/api/internal/heartbeat',
  HEARTBEAT_TOKEN: 'hb-token',
};

test('url: derived from HEARTBEAT_ENDPOINT, name encoded', () => {
  assert.equal(checkinUrl('nightly-export', env), 'https://ops.example.org/api/internal/crons/nightly-export/checkin');
  assert.equal(checkinUrl('a b/c', env), 'https://ops.example.org/api/internal/crons/a%20b%2Fc/checkin');
});

test('url: CRON_CHECKIN_ENDPOINT overrides, trailing slash tolerated', () => {
  const e = { ...env, CRON_CHECKIN_ENDPOINT: 'http://10.0.0.5:4000/api/internal/crons/' };
  assert.equal(checkinUrl('job', e), 'http://10.0.0.5:4000/api/internal/crons/job/checkin');
});

test('url: none without an endpoint', () => {
  assert.equal(checkinUrl('job', {}), null);
  assert.equal(checkinUrl('job', { HEARTBEAT_ENDPOINT: 'https://x.example/elsewhere' }), null);
});

test('checkin posts status, duration and error class with the bearer', async () => {
  const t = scriptedTransport([{ status: 202, body: '{}' }]);
  assert.equal(await checkin('job', 'fail', { durationMs: 12, error: 'TimeoutError', env, transport: t }), true);
  assert.equal(t.calls.length, 1);
  const [call] = t.calls;
  assert.equal(call.url, 'https://ops.example.org/api/internal/crons/job/checkin');
  assert.equal(call.headers.Authorization, 'Bearer hb-token');
  assert.equal(call.headers['Content-Type'], 'application/json');
  assert.deepEqual(JSON.parse(call.body), { status: 'fail', duration_ms: 12, error: 'TimeoutError' });
});

test('checkin sends no error that is not a short class name', async () => {
  const t = scriptedTransport([{ status: 202, body: '{}' }]);
  await checkin('job', 'fail', { error: 'user jane@example.org broke it', env, transport: t });
  assert.deepEqual(JSON.parse(t.calls[0].body), { status: 'fail' });
});

test('checkin is a no-op without endpoint or token, and refuses an unknown status', async () => {
  const t = scriptedTransport([{ status: 202, body: '{}' }]);
  assert.equal(await checkin('job', 'success', { env: { HEARTBEAT_ENDPOINT: env.HEARTBEAT_ENDPOINT }, transport: t }), false);
  assert.equal(await checkin('job', 'success', { env: { HEARTBEAT_TOKEN: 'x' }, transport: t }), false);
  assert.equal(await checkin('job', 'done', { env, transport: t }), false);
  assert.equal(t.calls.length, 0);
});

test('checkin never throws: transport errors and non-2xx are false', async () => {
  assert.equal(await checkin('job', 'start', { env, transport: scriptedTransport([new Error('ECONNREFUSED')]) }), false);
  assert.equal(await checkin('job', 'start', { env, transport: scriptedTransport([{ status: 403, body: '' }]) }), false);
});

test('withCheckin: start, then success with the duration; returns the job result', async () => {
  const t = scriptedTransport([{ status: 202, body: '{}' }]);
  const result = await withCheckin('job', async () => 'done', { env, transport: t });
  assert.equal(result, 'done');
  const bodies = t.calls.map((c) => JSON.parse(c.body));
  assert.equal(bodies[0].status, 'start');
  assert.equal(bodies[1].status, 'success');
  assert.equal(typeof bodies[1].duration_ms, 'number');
});

test('withCheckin: a failing job reports fail with its class and rethrows', async () => {
  const t = scriptedTransport([{ status: 202, body: '{}' }]);
  class ExportError extends Error {}
  await assert.rejects(
    withCheckin('job', async () => { throw new ExportError('row 17: Jane Doe'); }, { env, transport: t }),
    ExportError
  );
  const last = JSON.parse(t.calls.at(-1).body);
  assert.equal(last.status, 'fail');
  assert.equal(last.error, 'ExportError');
  assert.ok(!t.calls.some((c) => c.body.includes('Jane')));
});

test('withCheckin: a thrown string, number or null never leaves the process', async () => {
  for (const thrown of ['mario.rossi', 'user_4711', 4711, null]) {
    const t = scriptedTransport([{ status: 202, body: '{}' }]);
    await assert.rejects(withCheckin('job', async () => { throw thrown; }, { env, transport: t }), (e) => e === thrown);
    const last = JSON.parse(t.calls.at(-1).body);
    assert.equal(last.status, 'fail');
    assert.equal('error' in last, false);
    assert.ok(!t.calls.some((c) => c.body.includes('mario') || c.body.includes('4711')));
  }
});

test('withCheckin: a thrown plain object sends its constructor name, never its fields', async () => {
  const t = scriptedTransport([{ status: 202, body: '{}' }]);
  await assert.rejects(withCheckin('job', async () => { throw { user: 'mario.rossi' }; }, { env, transport: t }));
  const last = JSON.parse(t.calls.at(-1).body);
  assert.equal(last.error, 'Object');
  assert.ok(!t.calls.some((c) => c.body.includes('mario')));
});

test('withCheckin: a check-in outage never fails the job', async () => {
  const t = scriptedTransport([new Error('down')]);
  assert.equal(await withCheckin('job', () => 7, { env, transport: t }), 7);
});

test('errorClass keeps class names only', () => {
  assert.equal(errorClass(new TypeError('x')), 'TypeError');
  assert.equal(errorClass('PDOException'), 'PDOException');
  assert.equal(errorClass('two words'), undefined);
  assert.equal(errorClass(undefined), undefined);
});

test('exported from the package index', () => {
  assert.equal(typeof index.cronCheckin, 'function');
  assert.equal(typeof index.withCronCheckin, 'function');
});
