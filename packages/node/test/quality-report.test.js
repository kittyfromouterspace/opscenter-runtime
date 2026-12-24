import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import * as report from '../src/quality/report.js';
import { tempDir } from './helpers.js';

const SHA = 'a'.repeat(40);

function fakeCmd({ head = SHA, dirty = '', remote = '  origin/main\n', gh = { code: 0, output: '' } } = {}) {
  const calls = [];
  const cmd = async (argv) => {
    calls.push(argv);
    const key = argv.slice(0, 3).join(' ');
    if (key.startsWith('git rev-parse')) return head === null ? { code: 128, output: 'fatal' } : { code: 0, output: head + '\n' };
    if (key.startsWith('git status')) return { code: 0, output: dirty };
    if (key.startsWith('git branch -r')) return { code: 0, output: remote };
    if (argv[0] === 'gh') return gh;
    return { code: 1, output: 'unexpected' };
  };
  cmd.calls = calls;
  return cmd;
}

const gateRun = (logDir, status = 'ok') => ({
  status,
  logDir,
  results: {
    test: { status: 'ok', output: 'x', durationMs: 5 },
    format: { status: 'warning', output: 'w1\nw2\nw3\nw4\nw5\nw6', durationMs: 2 },
    compile: { status: 'ok', output: '', durationMs: 9 },
  },
});

test('report schema 1: keys, sorted steps, summary of non-ok steps', async () => {
  const logDir = tempDir();
  const r = await report.write(gateRun(logDir), { cwd: logDir, repo: 'shop', toolchain: { node: '22.1.0' }, cmd: fakeCmd() });
  const onDisk = JSON.parse(readFileSync(report.path(logDir), 'utf8'));
  assert.deepEqual(onDisk, r);
  assert.deepEqual(Object.keys(r).sort(), ['cache', 'dirty', 'generated_at', 'log_dir', 'repo', 'schema', 'sha', 'status', 'steps', 'toolchain'].sort());
  assert.equal(r.schema, 1);
  assert.equal(r.repo, 'shop');
  assert.equal(r.sha, SHA);
  assert.equal(r.dirty, false);
  assert.match(r.generated_at, /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/);
  assert.deepEqual(r.steps.map((s) => s.name), ['compile', 'format', 'test']);
  assert.equal(r.steps[1].summary, 'w1\nw2\nw3\nw4\nw5');
  assert.equal(r.steps[0].summary, null);
  assert.equal(r.steps[2].log, `${logDir}/latest-test.log`);
});

test('attest posts success/failure on the SHA with the context', async () => {
  const logDir = tempDir();
  await report.write(gateRun(logDir, 'failed'), { cwd: logDir, cmd: fakeCmd() });
  const cmd = fakeCmd();
  const a = await report.attest(logDir, { cwd: logDir, cmd });
  assert.equal(a.result, 'ok');
  const gh = cmd.calls.find((c) => c[0] === 'gh');
  assert.ok(gh.includes(`repos/{owner}/{repo}/statuses/${SHA}`));
  assert.ok(gh.includes('state=failure'));
  assert.ok(gh.includes('context=ops-center/quality-gate'));
  assert.ok(gh.includes('description=gate failed: 3 steps (2 ok, 1 warning, 0 error, 0 skip)'), gh.join(' '));
});

test('attest refuses: no report, dirty tree, stale SHA, unpushed commit; gh missing is a skip', async () => {
  const empty = tempDir();
  assert.equal((await report.attest(empty, { cwd: empty, cmd: fakeCmd() })).result, 'skip');

  const dirtyDir = tempDir();
  await report.write(gateRun(dirtyDir), { cwd: dirtyDir, cmd: fakeCmd({ dirty: ' M x\n' }) });
  assert.match((await report.attest(dirtyDir, { cwd: dirtyDir, cmd: fakeCmd() })).message, /dirty tree/);

  const logDir = tempDir();
  await report.write(gateRun(logDir), { cwd: logDir, cmd: fakeCmd() });
  assert.match((await report.attest(logDir, { cwd: logDir, cmd: fakeCmd({ head: 'b'.repeat(40) }) })).message, /HEAD is bbbbbbbbb/);
  assert.match((await report.attest(logDir, { cwd: logDir, cmd: fakeCmd({ remote: '' }) })).message, /not on a remote branch/);
  assert.equal((await report.attest(logDir, { cwd: logDir, cmd: fakeCmd({ gh: { code: 127, output: '' } }) })).result, 'skip');
  assert.equal((await report.attest(logDir, { cwd: logDir, cmd: fakeCmd({ gh: { code: 1, output: 'HTTP 422' } }) })).result, 'error');
});
