import { test } from 'node:test';
import assert from 'node:assert/strict';
import dgram from 'node:dgram';
import { host, port, appName, gatewayFromRouteTable, formatLine, createSyslog, MAX_BYTES } from '../src/syslog.js';
import { tempDir, writeFile } from './helpers.js';

const table =
  'Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\n' +
  'eth0\t000114AC\t00000000\t0001\t0\t0\t0\t00FFFFFF\n' +
  'eth0\t00000000\t010114AC\t0003\t0\t0\t0\t00000000\n';

test('gateway from /proc/net/route (little-endian hex)', () => {
  assert.equal(gatewayFromRouteTable(table), '172.20.1.1');
  assert.equal(gatewayFromRouteTable('Iface\tDestination\n'), null);
});

test('host: SYSLOG_HOST, else gateway, else 127.0.0.1; port and app name', () => {
  const dir = tempDir();
  const rt = writeFile(dir, 'route', table);
  assert.equal(host({ env: { SYSLOG_HOST: '10.0.0.5' }, routeTable: rt }), '10.0.0.5');
  assert.equal(host({ env: {}, routeTable: rt }), '172.20.1.1');
  assert.equal(host({ env: {}, routeTable: `${dir}/missing` }), '127.0.0.1');
  assert.equal(port({}), 514);
  assert.equal(port({ SYSLOG_PORT: '1514' }), 1514);
  assert.equal(port({ SYSLOG_PORT: 'x' }), 514);
  assert.equal(appName({ HEARTBEAT_PROJECT_SLUG: 'shop' }), 'shop');
  assert.equal(appName({ OPSCENTER_APP_NAME: 'w', HEARTBEAT_PROJECT_SLUG: 'shop' }), 'w');
  assert.equal(appName({}), 'node');
});

test('RFC 3164 line: local0 priority, padded day, truncated', () => {
  const date = new Date(2026, 0, 5, 9, 4, 7);
  const line = formatLine({ severity: 'err', message: 'boom', appName: 'shop', hostname: 'vm1', pid: 42, date });
  assert.equal(line, '<131>Jan  5 09:04:07 vm1 shop[42]: boom');
  assert.equal(formatLine({ severity: 'info', message: 'x', appName: 'a', hostname: 'h', pid: 1, date }).slice(0, 5), '<134>');
  const long = formatLine({ severity: 'info', message: 'y'.repeat(20000), appName: 'a', hostname: 'h', pid: 1, date });
  assert.equal(Buffer.byteLength(long), MAX_BYTES);
});

test('createSyslog sends one datagram per line', async () => {
  const server = dgram.createSocket('udp4');
  await new Promise((r) => server.bind(0, '127.0.0.1', r));
  const got = new Promise((resolve) => server.once('message', (m) => resolve(m.toString())));
  const log = createSyslog({ host: '127.0.0.1', port: server.address().port, appName: 'shop' });
  log.send('hello', 'warning');
  const msg = await got;
  assert.match(msg, /^<132>\w{3} [ \d]\d \d\d:\d\d:\d\d \S+ shop\[\d+\]: hello$/);
  log.close();
  server.close();
});
