import { test } from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readlinkSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { runGate, runOne, formatReport, toolchainMismatch, toolchainDrift } from '../src/quality/gate.js';
import { ROW } from '../src/quality/auditor.js';
import { command } from '../src/quality/steps.js';
import { tempDir } from './helpers.js';
import { step } from './quality-helpers.js';

const ok = { status: 'ok', output: 'fine' };

test('all green: status ok, every step and the auditor have a row and a log', async () => {
  const logDir = tempDir();
  const config = { phases: [{ name: 'compile', blocking: true, steps: [step('compile', ok)] }, { name: 'dev', steps: [step('a', ok), step('b', ok)] }] };
  const r = await runGate(config, { cwd: tempDir(), logDir });
  assert.equal(r.status, 'ok');
  assert.deepEqual(Object.keys(r.results).sort(), ['a', 'auditor', 'b', 'compile']);
  for (const name of ['compile', 'a', 'b', 'auditor']) {
    const link = join(logDir, `latest-${name}.log`);
    assert.ok(existsSync(link), name);
    assert.match(readlinkSync(link), new RegExp(`${name}-.*\\.log$`));
  }
  assert.equal(readFileSync(join(logDir, 'latest-a.log'), 'utf8'), 'fine');
});

test('a failing blocking phase skips everything after it, and removes their stale logs', async () => {
  const logDir = tempDir();
  writeFileSync(join(logDir, 'stale.log'), 'old');
  const config = { phases: [{ name: 'compile', blocking: true, steps: [step('compile', { status: 'error', output: 'syntax error' })] }, { name: 'dev', steps: [step('a', ok)] }] };
  const r = await runGate(config, { cwd: tempDir(), logDir });
  assert.equal(r.status, 'failed');
  assert.equal(r.results.a.status, 'skip');
  assert.match(r.results.a.output, /compile failed/);
  assert.equal(existsSync(join(logDir, 'latest-a.log')), false);
});

test('a non-blocking failure does not hide the other steps', async () => {
  const ran = [];
  const config = {
    phases: [
      { name: 'dev', steps: [step('a', { status: 'error', output: 'bad' }), step('b', () => (ran.push('b'), ok))] },
      { name: 'test', steps: [step('t', () => (ran.push('t'), ok))] },
    ],
  };
  const r = await runGate(config, { cwd: tempDir(), logDir: tempDir() });
  assert.equal(r.status, 'failed');
  assert.deepEqual(ran.sort(), ['b', 't']);
});

test('a warning does not fail the gate; a crashing step becomes an error row', async () => {
  const config = { phases: [{ name: 'dev', steps: [step('w', { status: 'warning', output: 'meh' }), step('boom', () => { throw new Error('kaput'); })] }] };
  const r = await runGate(config, { cwd: tempDir(), logDir: tempDir() });
  assert.equal(r.results.w.status, 'warning');
  assert.equal(r.results.boom.status, 'error');
  assert.match(r.results.boom.output, /kaput/);
  assert.equal(r.status, 'failed');
});

test('steps of one phase run in parallel', async () => {
  const wait = (ms) => new Promise((res) => setTimeout(res, ms));
  const slow = (name) => step(name, async () => (await wait(300), ok));
  const started = Date.now();
  await runGate({ phases: [{ name: 'dev', steps: [slow('a'), slow('b'), slow('c')] }] }, { cwd: tempDir(), logDir: tempDir() });
  assert.ok(Date.now() - started < 800, `took ${Date.now() - started} ms`);
});

test('auditor: a silent strict step and an error without output fail the gate', async () => {
  const config = { phases: [{ name: 'dev', steps: [step('quiet', { status: 'ok', output: '' }, { audit: 'strict' }), step('mute', { status: 'error', output: '' }), step('fine-silent', { status: 'ok', output: '' })] }] };
  const r = await runGate(config, { cwd: tempDir(), logDir: tempDir() });
  assert.equal(r.results.auditor.status, 'error');
  assert.match(r.results.auditor.output, /quiet: silent_step/);
  assert.match(r.results.auditor.output, /mute: unhandled_error/);
  assert.doesNotMatch(r.results.auditor.output, /fine-silent/);
});

test('toolchain pins from .tool-versions must match', async () => {
  const cwd = tempDir();
  writeFileSync(join(cwd, '.tool-versions'), 'nodejs 22.1.0\nphp 8.4.1 # pinned\n');
  assert.deepEqual(toolchainMismatch(cwd, { node: '22.1.0', php: '8.4.1' }), []);
  assert.deepEqual(toolchainMismatch(cwd, { node: '20.0.0' }), ['nodejs 22.1.0 pinned in .tool-versions, found 20.0.0']);
  const r = await runGate({ phases: [{ name: 'dev', steps: [step('a', ok)] }] }, { cwd, logDir: tempDir(), toolchain: { node: '20.0.0' } });
  assert.equal(r.status, 'failed');
  assert.equal(r.results.toolchain.status, 'error');
});

test('toolchain drift: major/minor mismatch is an error, patch-level a warning, a shorter pin is a prefix', () => {
  const cwd = tempDir();
  writeFileSync(join(cwd, '.tool-versions'), 'nodejs 22.23.5\nphp 8.4.27\n');
  assert.deepEqual(toolchainDrift(cwd, { node: '22.23.5', php: '8.4.27' }), { errors: [], warnings: [] });
  assert.deepEqual(toolchainDrift(cwd, { php: '8.4.28' }), { errors: [], warnings: ['php 8.4.27 pinned in .tool-versions, found 8.4.28 (patch-level difference)'] });
  assert.deepEqual(toolchainDrift(cwd, { php: '8.5.0' }).errors, ['php 8.4.27 pinned in .tool-versions, found 8.5.0']);
  assert.deepEqual(toolchainDrift(cwd, { node: '26.8.1' }).errors, ['nodejs 22.23.5 pinned in .tool-versions, found 26.8.1']);
  assert.equal(toolchainDrift(cwd, { php: '9.4.27' }).errors.length, 1); // same minor, other major
  assert.deepEqual(toolchainDrift(cwd, { php: '8.40.27' }).errors.length, 1); // 8.4 vs 8.40 is not a patch difference
  writeFileSync(join(cwd, '.tool-versions'), 'nodejs 22\nphp 8.4\n');
  assert.deepEqual(toolchainDrift(cwd, { node: '22.23.5', php: '8.4.28' }), { errors: [], warnings: [] });
  assert.equal(toolchainDrift(cwd, { php: '8.5.1' }).errors.length, 1);
  writeFileSync(join(cwd, '.tool-versions'), 'php 8.4.x\n');
  assert.equal(toolchainDrift(cwd, { php: '8.4.28' }).errors.length, 1); // non-numeric pin: exact, never a patch warning
  writeFileSync(join(cwd, '.tool-versions'), 'php system\n');
  assert.equal(toolchainDrift(cwd, { php: '8.4.28' }).errors.length, 1); // non-numeric pins compare exactly
  writeFileSync(join(cwd, '.tool-versions'), 'php 8.4.27\n');
  assert.equal(toolchainDrift(cwd, { php: '8.4.27-rc1' }).errors.length, 1); // so does a non-numeric found version
  // toolchainMismatch stays: the blocking (error) part only.
  writeFileSync(join(cwd, '.tool-versions'), 'php 8.4.27\n');
  assert.deepEqual(toolchainMismatch(cwd, { php: '8.4.28' }), []);
});

test('toolchain drift in a gate: a patch-level difference is a warning row and every step still runs', async () => {
  const cwd = tempDir();
  const logDir = tempDir();
  writeFileSync(join(cwd, '.tool-versions'), 'php 8.4.27\n');
  const r = await runGate({ phases: [{ name: 'dev', steps: [step('a', ok)] }] }, { cwd, logDir, toolchain: { php: '8.4.28' } });
  assert.equal(r.status, 'ok');
  assert.equal(r.results.a.status, 'ok');
  assert.equal(r.results.toolchain.status, 'warning');
  assert.equal(r.results.toolchain.summary, 'php 8.4.27 pinned in .tool-versions, found 8.4.28 (patch-level difference)');
  assert.equal(r.results[ROW].status, 'ok', r.results[ROW].output);
  assert.ok(existsSync(join(logDir, 'latest-toolchain.log')));
  const minor = await runGate({ phases: [{ name: 'dev', steps: [step('a', ok)] }] }, { cwd, logDir, toolchain: { php: '8.3.9' } });
  assert.equal(minor.status, 'failed');
  assert.equal(minor.results.toolchain.status, 'error');
  assert.equal(minor.results.a, undefined);
});

test('command step: exit 0 ok, non-zero error (or warning), missing binary reported', async () => {
  const cwd = tempDir();
  const node = process.execPath;
  assert.equal((await command('x', [node, '-e', 'console.log("hi")']).run({ cwd, env: process.env })).status, 'ok');
  const bad = await command('x', [node, '-e', 'process.exit(3)']).run({ cwd, env: process.env });
  assert.equal(bad.status, 'error');
  assert.match(bad.output, /exited 3/);
  assert.equal((await command('x', [node, '-e', 'process.exit(1)'], { warnOnly: true }).run({ cwd, env: process.env })).status, 'warning');
  const missing = await command('x', ['definitely-not-a-binary-xyz']).run({ cwd, env: process.env });
  assert.equal(missing.status, 'error');
  assert.match(missing.output, /could not run/);
  assert.equal((await command('x', [node], { when: () => 'no config' }).run({ cwd, env: process.env })).status, 'skip');
});

test('runOne runs a single step and logs it; the text report marks each row', async () => {
  const logDir = tempDir();
  const config = { phases: [{ name: 'dev', steps: [step('a', { status: 'error', output: 'line1\nline2' })] }] };
  const r = await runOne(config, 'a', { cwd: tempDir(), logDir });
  assert.equal(r.status, 'error');
  assert.ok(existsSync(join(logDir, 'latest-a.log')));
  assert.equal(await runOne(config, 'nope', { cwd: tempDir(), logDir }), null);
  const text = formatReport({ status: 'failed', logDir, results: { a: r, b: { status: 'ok' } } });
  assert.match(text, /✗ a\n {4}line1\n {4}line2\n✓ b/);
  assert.match(text, /== FAILED ==$/);
});

test('a step that skips itself loses the latest log of an earlier run', async () => {
  const logDir = tempDir();
  const cwd = tempDir();
  let result = ok;
  const config = { phases: [{ name: 'dev', steps: [step('maybe', () => result)] }] };
  await runGate(config, { cwd, logDir });
  assert.ok(existsSync(join(logDir, 'latest-maybe.log')));
  result = { status: 'skip', output: 'SKIP: nothing to do' };
  await runGate(config, { cwd, logDir });
  assert.equal(existsSync(join(logDir, 'latest-maybe.log')), false);
});
