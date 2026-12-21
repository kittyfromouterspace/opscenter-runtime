import { test } from 'node:test';
import assert from 'node:assert/strict';
import { allowed, assertAllowed } from '../src/url-policy.js';

test('https is always allowed', () => {
  assert.equal(allowed('https://ops.example.com/x', {}), true);
});

test('plain http only to loopback, private literals or listed hosts', () => {
  for (const url of [
    'http://127.0.0.1:4000/x',
    'http://localhost/x',
    'http://10.1.2.3/x',
    'http://172.20.1.1:4000/x',
    'http://192.168.0.9/x',
    'http://169.254.1.1/x',
    'http://[::1]/x',
    'http://[fd00::1]/x',
    'http://[fe80::1]/x',
  ]) {
    assert.equal(allowed(url, {}), true, url);
  }
  for (const url of ['http://ops.example.com/x', 'http://8.8.8.8/x', 'http://172.32.0.1/x', 'ftp://10.0.0.1/x', 'nonsense']) {
    assert.equal(allowed(url, {}), false, url);
  }
  assert.equal(allowed('http://ops.bridge.internal/x', { OPSCENTER_PLAIN_HTTP_HOSTS: 'a, ops.bridge.internal' }), true);
});

test('assertAllowed throws with guidance', () => {
  assert.throws(() => assertAllowed('http://ops.example.com/x', {}), /OPSCENTER_PLAIN_HTTP_HOSTS/);
});
