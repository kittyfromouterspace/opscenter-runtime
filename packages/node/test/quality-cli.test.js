import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { resolveLogDir } from '../src/quality/logdir.js';
import { gitRepo } from './quality-helpers.js';

const BIN = fileURLToPath(new URL('../bin/opscenter-quality.js', import.meta.url));
const cli = (cwd, args) =>
  new Promise((res) => execFile(process.execPath, [BIN, ...args], { cwd, env: { ...process.env, CI: '' } }, (err, stdout, stderr) => res({ code: err ? err.code : 0, out: stdout + stderr })));

const CONFIG = `export default ({ steps }) => ({
  repo: 'demo',
  phases: [
    { name: 'compile', blocking: true, steps: [steps.command('compile', [process.execPath, '-e', 'console.log("built")'])] },
    { name: 'dev', steps: [steps.command('lint', [process.execPath, '-e', 'process.exit(process.env.LINT_FAIL ? 1 : 0)'], { fix: [process.execPath, '-e', 'require("fs").writeFileSync("fixed.txt","y")'] })] },
  ],
});
`;

test('CLI: function config, gate writes the report, list, single step, fix', async () => {
  const { dir } = gitRepo({ 'quality.config.mjs': CONFIG });
  const gate = await cli(dir, ['gate']);
  assert.equal(gate.code, 0, gate.out);
  assert.match(gate.out, /✓ compile[\s\S]*✓ lint[\s\S]*== OK ==/);
  assert.match(gate.out, /attest: skip — .*not on a remote branch/);
  const report = JSON.parse(readFileSync(join((await resolveLogDir(dir)).dir, 'gate-report.json'), 'utf8'));
  assert.equal(report.repo, 'demo');
  assert.equal(report.status, 'ok');
  assert.ok(report.toolchain.node);
  assert.equal((await cli(dir, ['list'])).out, 'compile\nlint (fixable)\n');
  assert.equal((await cli(dir, ['lint'])).code, 0);
  assert.equal((await cli(dir, ['nope'])).code, 2);
  assert.equal((await cli(dir, ['fix'])).code, 0);
  assert.ok(existsSync(join(dir, 'fixed.txt')));
});

test('CLI: a red step makes the gate exit 1; no config exits 2', async () => {
  const { dir } = gitRepo({ 'quality.config.mjs': CONFIG.replace('process.env.LINT_FAIL ? 1 : 0', '1') });
  const gate = await cli(dir, ['gate']);
  assert.equal(gate.code, 1);
  assert.match(gate.out, /✗ lint[\s\S]*== FAILED ==/);
  const empty = gitRepo({ 'a': 'x' });
  writeFileSync(join(empty.dir, 'b'), 'y');
  assert.equal((await cli(empty.dir, ['gate'])).code, 2);
});

test('CLI: large step output reaches a pipe in full before exit', async () => {
  const big = `export default ({ steps }) => ({ repo: 'big', phases: [
    { name: 'dev', steps: [steps.command('noisy', [process.execPath, '-e', 'process.stdout.write("x".repeat(400000)); process.exit(1)'])] },
    { name: 'end', steps: [steps.command('last', [process.execPath, '-e', '0'])] },
  ] });\n`;
  const { dir } = gitRepo({ 'quality.config.mjs': big });
  const gate = await cli(dir, ['gate']);
  assert.equal(gate.code, 1);
  assert.match(gate.out, /✓ last[\s\S]*== FAILED ==[\s\S]*attest:/);
});
