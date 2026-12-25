import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  ingestUrl, service, component, artifactHash, level, buildEntry, createShipper, createLogger, idleBeatMs,
  environment, envPair,
} from '../src/victorialogs.js';
import { scriptedTransport } from './helpers.js';

test('ingest URL from VICTORIALOGS_URL; unset or not http(s) means none', () => {
  assert.equal(ingestUrl({ VICTORIALOGS_URL: 'http://172.20.1.1:9428' }), 'http://172.20.1.1:9428/insert/jsonline');
  assert.equal(ingestUrl({ VICTORIALOGS_URL: 'http://172.20.1.1:9428/' }), 'http://172.20.1.1:9428/insert/jsonline');
  assert.equal(ingestUrl({ VICTORIALOGS_URL: ' https://logs.example.com ' }), 'https://logs.example.com/insert/jsonline');
  assert.equal(ingestUrl({}), null);
  assert.equal(ingestUrl({ VICTORIALOGS_URL: '' }), null);
  assert.equal(ingestUrl({ VICTORIALOGS_URL: 'ftp://x' }), null);
  assert.equal(ingestUrl({ VICTORIALOGS_URL: 'not a url' }), null);
});

test('service is the project slug first; a process name goes to component', () => {
  assert.equal(service({ HEARTBEAT_PROJECT_SLUG: 'example_app', OPSCENTER_APP_NAME: 'worker' }), 'example_app');
  assert.equal(service({ OPSCENTER_APP_NAME: 'worker' }), 'worker');
  assert.equal(service({}), 'node');
  assert.equal(component({ OPSCENTER_APP_NAME: 'worker' }), 'worker');
  assert.equal(component({}), 'app');
});

test('artifact hash: ARTIFACT_HASH cut to 12, else the hostname suffix', () => {
  assert.equal(artifactHash({ ARTIFACT_HASH: '0123456789abcdef0123' }, 'x'), '0123456789ab');
  assert.equal(artifactHash({}, 'example-app-a4b5d35ff374'), 'a4b5d35ff374');
  assert.equal(artifactHash({}, 'laptop'), undefined);
});

test('levels use the Elixir names', () => {
  assert.equal(level('err'), 'error');
  assert.equal(level('warn'), 'warning');
  assert.equal(level('crit'), 'critical');
  assert.equal(level('emerg'), 'emergency');
  assert.equal(level('INFO'), 'info');
  assert.equal(level('bogus'), 'info');
  assert.equal(level(undefined), 'info');
});

test('an entry carries the B-313 fields and drops empty ones', () => {
  const date = new Date('2026-12-25T10:00:00.123Z');
  const e = buildEntry({
    message: 'payment captured', severity: 'warn', date,
    env: { HEARTBEAT_PROJECT_SLUG: 'example_app' }, hostname: 'example-app-0123456789ab',
  });
  assert.deepEqual(e, {
    _msg: 'payment captured',
    _time: '2026-12-25T10:00:00.123Z',
    level: 'warning',
    service: 'example_app',
    host: 'example-app-0123456789ab',
    source: 'app',
    component: 'app',
    artifact_hash: '0123456789ab',
  });
  const bare = buildEntry({ message: 'x', env: {}, hostname: 'laptop', component: 'stderr' });
  assert.equal(bare.component, 'stderr');
  assert.equal('artifact_hash' in bare, false);
});

// B-64: core exports OPS_CENTER_ENVIRONMENT (test | live) and, for a linked
// test/live pair, OPS_CENTER_ENV_PAIR (the live project's slug).
test('environment and pair come from the variables core sets; empty means unset', () => {
  assert.equal(environment({ OPS_CENTER_ENVIRONMENT: 'test' }), 'test');
  assert.equal(environment({ OPS_CENTER_ENVIRONMENT: ' live ' }), 'live');
  assert.equal(environment({ OPS_CENTER_ENVIRONMENT: '' }), undefined);
  assert.equal(environment({}), undefined);
  assert.equal(envPair({ OPS_CENTER_ENV_PAIR: 'example_app' }), 'example_app');
  assert.equal(envPair({ OPS_CENTER_ENV_PAIR: '' }), undefined);
  assert.equal(envPair({}), undefined);
});

test('an entry carries environment and env_pair when set, and leaves them out otherwise', () => {
  const paired = buildEntry({
    message: 'x', env: { HEARTBEAT_PROJECT_SLUG: 'example_app_test', OPS_CENTER_ENVIRONMENT: 'test', OPS_CENTER_ENV_PAIR: 'example_app' },
    hostname: 'laptop',
  });
  assert.equal(paired.environment, 'test');
  assert.equal(paired.env_pair, 'example_app');

  const lone = buildEntry({ message: 'x', env: { OPS_CENTER_ENVIRONMENT: 'live' }, hostname: 'laptop' });
  assert.equal(lone.environment, 'live');
  assert.equal('env_pair' in lone, false);

  const unset = buildEntry({ message: 'x', env: { OPS_CENTER_ENV_PAIR: '' }, hostname: 'laptop' });
  assert.equal('environment' in unset, false);
  assert.equal('env_pair' in unset, false);
});

const ok = { status: 204, body: '' };
const env = { VICTORIALOGS_URL: 'http://127.0.0.1:9', HEARTBEAT_PROJECT_SLUG: 'example_app' };

test('lines are batched into one newline-joined POST on flush', async () => {
  const transport = scriptedTransport([ok]);
  const s = createShipper({ env, transport, hostname: 'h', flushMs: 60_000, idleBeatMs: 0 });
  s.send('one', 'info');
  s.send('two', 'error', { component: 'stderr' });
  await s.flush();
  assert.equal(transport.calls.length, 1);
  const { url, headers, body } = transport.calls[0];
  assert.equal(url, 'http://127.0.0.1:9/insert/jsonline');
  assert.equal(headers['content-type'], 'application/stream+json');
  const lines = body.split('\n').map((l) => JSON.parse(l));
  assert.deepEqual(lines.map((l) => [l._msg, l.level, l.component, l.service]), [
    ['one', 'info', 'app', 'example_app'],
    ['two', 'error', 'stderr', 'example_app'],
  ]);
  await s.close();
});

test('shipped lines and the idle line carry the environment fields (B-64)', async () => {
  const envEnv = { ...env, OPS_CENTER_ENVIRONMENT: 'test', OPS_CENTER_ENV_PAIR: 'example_app' };
  const transport = scriptedTransport([ok]);
  const s = createShipper({ env: envEnv, transport, hostname: 'h', flushMs: 60_000, idleBeatMs: 0 });
  s.send('one', 'error');
  await s.flush();
  const line = JSON.parse(transport.calls[0].body);
  assert.deepEqual([line.environment, line.env_pair], ['test', 'example_app']);
  await s.close();

  const beats = scriptedTransport([ok]);
  const b = createShipper({ env: envEnv, transport: beats, hostname: 'h', flushMs: 10, idleBeatMs: 30 });
  await new Promise((r) => setTimeout(r, 120));
  await b.close();
  const beat = JSON.parse(beats.calls[0].body.split('\n')[0]);
  assert.deepEqual([beat.component, beat.environment, beat.env_pair], ['log_shipper', 'test', 'example_app']);
});

test('a full batch is sent without waiting for the timer', async () => {
  const transport = scriptedTransport([ok]);
  const s = createShipper({ env, transport, hostname: 'h', flushMs: 60_000, maxBatch: 3, idleBeatMs: 0 });
  for (const m of ['a', 'b', 'c', 'd']) s.send(m);
  await new Promise((r) => setImmediate(r));
  assert.equal(transport.calls.length, 1);
  assert.equal(transport.calls[0].body.split('\n').length, 3);
  await s.close();
  assert.equal(transport.calls.length, 2);
});

test('the timer flushes', async () => {
  const transport = scriptedTransport([ok]);
  const s = createShipper({ env, transport, hostname: 'h', flushMs: 20, idleBeatMs: 0 });
  s.send('tick');
  await new Promise((r) => setTimeout(r, 80));
  assert.equal(transport.calls.length, 1);
  await s.close();
});

test('a failed POST hands the lines to the fallback; nothing throws', async () => {
  for (const response of [new Error('ECONNREFUSED'), { status: 500, body: 'no' }]) {
    const fell = [];
    const fallback = { send: (m, sev) => fell.push([m, sev]), close() {} };
    const s = createShipper({ env, transport: scriptedTransport([response]), hostname: 'h', flushMs: 60_000, idleBeatMs: 0, fallback });
    s.send('kept', 'error');
    await s.flush();
    assert.deepEqual(fell, [['kept', 'error']]);
    await s.close();
  }
});

test('an idle line after the interval with nothing shipped; never when off', async () => {
  const transport = scriptedTransport([ok]);
  const s = createShipper({ env, transport, hostname: 'h', flushMs: 10, idleBeatMs: 30 });
  await new Promise((r) => setTimeout(r, 120));
  await s.close();
  assert.ok(transport.calls.length >= 1);
  const beat = JSON.parse(transport.calls[0].body.split('\n')[0]);
  assert.equal(beat.component, 'log_shipper');
  assert.match(beat._msg, /^\[log-shipper\] idle/);

  const quiet = scriptedTransport([ok]);
  const off = createShipper({ env, transport: quiet, hostname: 'h', flushMs: 10, idleBeatMs: 0 });
  await new Promise((r) => setTimeout(r, 60));
  await off.close();
  assert.equal(quiet.calls.length, 0);
});

test('idle beat interval: 5 min default, OPSCENTER_LOG_IDLE_BEAT_MS, off', () => {
  assert.equal(idleBeatMs({}), 300_000);
  assert.equal(idleBeatMs({ OPSCENTER_LOG_IDLE_BEAT_MS: '1000' }), 1000);
  assert.equal(idleBeatMs({ OPSCENTER_LOG_IDLE_BEAT_MS: 'off' }), 0);
});

test('createLogger: JSON with VICTORIALOGS_URL, syslog without', async () => {
  const json = createLogger({ env, transport: scriptedTransport([ok]) });
  assert.equal(json.kind, 'victorialogs');
  await json.close();
  const sys = createLogger({ env: { SYSLOG_HOST: '127.0.0.1' } });
  assert.equal(sys.kind, 'syslog');
  sys.close();
});
