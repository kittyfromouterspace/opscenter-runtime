import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import http from 'node:http';
import dgram from 'node:dgram';
import { fileURLToPath } from 'node:url';
import { tempDir, writeFile } from './helpers.js';

const BIN = fileURLToPath(new URL('../bin/opscenter-runtime-exec.js', import.meta.url));

function run(args, env, { onSpawn } = {}) {
  return new Promise((resolve) => {
    const child = spawn(process.execPath, [BIN, ...args], { env: { PATH: process.env.PATH, ...env } });
    let out = '';
    let err = '';
    child.stdout.on('data', (d) => (out += d));
    child.stderr.on('data', (d) => (err += d));
    child.on('exit', (code, signal) => resolve({ code, signal, out, err }));
    onSpawn?.(child);
  });
}

async function bundleServer(bundle) {
  const server = http.createServer((req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ bundle }));
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  return server;
}

const node = (code) => [process.execPath, '-e', code];

test('the child sees the bundle and the bootstrapped marker', async () => {
  const server = await bundleServer({ SECRET_X: 'v1' });
  const dir = tempDir();
  const r = await run(
    ['--', ...node('console.log(process.env.SECRET_X + "/" + process.env.OPSCENTER_RUNTIME_BOOTSTRAPPED)')],
    {
      OPSCENTER_BOOT_TOKEN_PATH: writeFile(dir, 'tok', 't'),
      OPS_CENTER_URL: `http://127.0.0.1:${server.address().port}`,
      OPSCENTER_FALLBACK_PATH: `${dir}/fb`,
    }
  );
  server.close();
  assert.equal(r.code, 0, r.err);
  assert.equal(r.out.trim(), 'v1/1');
});

test('without a boot token it just runs the command', async () => {
  const dir = tempDir();
  const r = await run(['--', ...node('process.exit(0)')], { OPSCENTER_BOOT_TOKEN_PATH: `${dir}/none` });
  assert.equal(r.code, 0, r.err);
});

test("the child's exit code is passed through", async () => {
  const dir = tempDir();
  const r = await run(['--', ...node('process.exit(7)')], { OPSCENTER_BOOT_TOKEN_PATH: `${dir}/none` });
  assert.equal(r.code, 7);
});

test('a bootstrap failure exits non-zero without starting the command', async () => {
  const dir = tempDir();
  const r = await run(['--', ...node('console.log("STARTED")')], {
    OPSCENTER_BOOT_TOKEN_PATH: writeFile(dir, 'tok', 't'),
    OPS_CENTER_URL: 'http://ops.example.invalid',
    OPSCENTER_FALLBACK_PATH: `${dir}/fb`,
  });
  assert.notEqual(r.code, 0);
  assert.doesNotMatch(r.out, /STARTED/);
  assert.match(r.err, /refusing to boot/);
});

test('SIGTERM is forwarded and the child can shut down cleanly', { timeout: 10_000 }, async () => {
  const dir = tempDir();
  const script = 'process.on("SIGTERM",()=>{console.log("TERM");process.exit(0)});console.log("READY");setInterval(()=>{},1000)';
  const r = await run(['--', ...node(script)], { OPSCENTER_BOOT_TOKEN_PATH: `${dir}/none` }, {
    onSpawn: (child) => {
      child.stdout.on('data', (d) => {
        if (String(d).includes('READY')) child.kill('SIGTERM');
      });
      // Without forwarding the child would run forever: kill the group after 5 s.
      setTimeout(() => {
        if (child.exitCode === null) child.kill('SIGKILL');
      }, 5000).unref();
    },
  });
  assert.match(r.out, /TERM/);
  assert.equal(r.code, 0);
});

test('--syslog copies stdout and stderr lines to UDP and still passes them through', async () => {
  const sock = dgram.createSocket('udp4');
  await new Promise((r) => sock.bind(0, '127.0.0.1', r));
  const got = [];
  sock.on('message', (m) => got.push(m.toString()));
  const dir = tempDir();
  const r = await run(['--syslog', '--', ...node('console.log("out-line");console.error("err-line")')], {
    OPSCENTER_BOOT_TOKEN_PATH: `${dir}/none`,
    SYSLOG_HOST: '127.0.0.1',
    SYSLOG_PORT: String(sock.address().port),
    HEARTBEAT_PROJECT_SLUG: 'shop',
  });
  await new Promise((res) => setTimeout(res, 100));
  sock.close();
  assert.equal(r.code, 0, r.err);
  assert.match(r.out, /out-line/);
  assert.match(r.err, /err-line/);
  assert.ok(got.some((l) => /^<134>.* shop\[\d+\]: out-line$/.test(l)), got.join('\n'));
  assert.ok(got.some((l) => /^<131>.* shop\[\d+\]: err-line$/.test(l)), got.join('\n'));
});

test('--syslog with VICTORIALOGS_URL ships stdout and stderr as JSON lines', async () => {
  const bodies = [];
  const server = http.createServer((req, res) => {
    let body = '';
    req.on('data', (d) => (body += d));
    req.on('end', () => {
      bodies.push({ url: req.url, type: req.headers['content-type'], body });
      res.writeHead(204);
      res.end();
    });
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const dir = tempDir();
  const r = await run(['--syslog', '--', ...node('console.log("out-line");console.error("err-line")')], {
    OPSCENTER_BOOT_TOKEN_PATH: `${dir}/none`,
    VICTORIALOGS_URL: `http://127.0.0.1:${server.address().port}`,
    HEARTBEAT_PROJECT_SLUG: 'example_app',
    OPS_CENTER_ENVIRONMENT: 'live',
    OPS_CENTER_ENV_PAIR: 'example_app',
  });
  server.close();
  assert.equal(r.code, 0, r.err);
  assert.match(r.out, /out-line/);
  assert.match(r.err, /err-line/);
  assert.ok(bodies.length >= 1, 'nothing was posted');
  assert.ok(bodies.every((b) => b.url === '/insert/jsonline' && b.type === 'application/stream+json'));
  const lines = bodies.flatMap((b) => b.body.split('\n')).map((l) => JSON.parse(l));
  const out = lines.find((l) => l._msg === 'out-line');
  const err = lines.find((l) => l._msg === 'err-line');
  assert.deepEqual([out.service, out.level, out.component, out.source], ['example_app', 'info', 'stdout', 'app']);
  assert.deepEqual([err.service, err.level, err.component], ['example_app', 'error', 'stderr']);
  // B-64: the environment fields ride every exec'd line.
  assert.deepEqual([out.environment, out.env_pair, err.environment, err.env_pair], ['live', 'example_app', 'live', 'example_app']);
});

test('--logs is an alias of --syslog', async () => {
  const sock = dgram.createSocket('udp4');
  await new Promise((r) => sock.bind(0, '127.0.0.1', r));
  const got = [];
  sock.on('message', (m) => got.push(m.toString()));
  const dir = tempDir();
  const r = await run(['--logs', '--', ...node('console.log("alias-line")')], {
    OPSCENTER_BOOT_TOKEN_PATH: `${dir}/none`,
    SYSLOG_HOST: '127.0.0.1',
    SYSLOG_PORT: String(sock.address().port),
    HEARTBEAT_PROJECT_SLUG: 'shop',
  });
  await new Promise((res) => setTimeout(res, 100));
  sock.close();
  assert.equal(r.code, 0, r.err);
  assert.ok(got.some((l) => /shop\[\d+\]: alias-line$/.test(l)), got.join('\n'));
});

test('usage error without a command', async () => {
  const r = await run([], {});
  assert.equal(r.code, 2);
  assert.match(r.err, /usage/);
});
