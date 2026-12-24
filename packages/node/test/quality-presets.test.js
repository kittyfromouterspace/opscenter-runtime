import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { sequence, junitTests } from '../src/quality/steps.js';
import { laravel, phpLint } from '../src/quality/presets/laravel.js';
import { nextjs } from '../src/quality/presets/nextjs.js';
import { planned } from '../src/quality/gate.js';
import { run } from '../src/quality/shell.js';
import { gitRepo } from './quality-helpers.js';
import { tempDir } from './helpers.js';

const node = process.execPath;
const ctx = (cwd) => ({ cwd, env: process.env });

test('sequence: stops at the first failure and logs each command', async () => {
  const cwd = tempDir();
  const okRun = await sequence('c', [[node, '-e', 'console.log("one")'], [node, '-e', 'console.log("two")']]).run(ctx(cwd));
  assert.equal(okRun.status, 'ok');
  assert.match(okRun.output, /one[\s\S]*two/);
  const bad = await sequence('c', [[node, '-e', 'process.exit(2)'], [node, '-e', 'console.log("never")']]).run(ctx(cwd));
  assert.equal(bad.status, 'error');
  assert.doesNotMatch(bad.output, /never/);
});

const junitWriter = (xml, code = 0) => [node, '-e', `require('fs').mkdirSync('out',{recursive:true});require('fs').writeFileSync('out/j.xml', ${JSON.stringify(xml)});process.exit(${code})`];
const suite = (cases) => `<testsuites><testsuite>${cases}</testsuite></testsuites>`;

test('junitTests: green, newly red, allowlisted red, and no report', async () => {
  const cwd = tempDir();
  const green = await junitTests({ argv: junitWriter(suite('<testcase name="a" file="tests/A.php"/>')), reportPath: 'out/j.xml' }).run(ctx(cwd));
  assert.equal(green.status, 'ok');
  assert.match(green.output, /1 cases; all green/);

  const red = junitWriter(suite(`<testcase name="a" file="${cwd}/tests/A.php"/><testcase name="b" file="${cwd}/tests/B.php"><failure>boom</failure></testcase>`), 1);
  const r = await junitTests({ argv: red, reportPath: 'out/j.xml' }).run(ctx(cwd));
  assert.equal(r.status, 'error');
  assert.match(r.output, /newly red[\s\S]*^tests\/B\.php$/m);

  mkdirSync(join(cwd, 'config'));
  writeFileSync(join(cwd, 'config/quality_allowlist.txt'), 'test:tests/B.php\n');
  const known = await junitTests({ argv: red, reportPath: 'out/j.xml' }).run(ctx(cwd));
  assert.equal(known.status, 'ok', known.output);
  assert.match(known.output, /1 known-red file/);

  const none = await junitTests({ argv: [node, '-e', 'process.exit(0)'], reportPath: 'out/missing.xml' }).run(ctx(cwd));
  assert.equal(none.status, 'error');
  const crashed = await junitTests({ argv: junitWriter(suite('<testcase name="a" file="tests/A.php"/>'), 255), reportPath: 'out/j.xml' }).run(ctx(cwd));
  assert.equal(crashed.status, 'error');
  const empty = await junitTests({ argv: junitWriter(suite('')), reportPath: 'out/j.xml' }).run(ctx(cwd));
  assert.equal(empty.status, 'error');
});

test('junitTests: Pest file="path::case" collapses to the file; env reaches the command', async () => {
  const cwd = tempDir();
  const xml = suite(`<testcase name="a" file="tests/A.php::it works"><failure>x</failure></testcase><testcase name="b" file="tests/A.php::it also works"><failure>y</failure></testcase>`);
  const argv = [node, '-e', `if (process.env.GATE_PROBE !== 'yes') process.exit(9); require('fs').mkdirSync('out',{recursive:true});require('fs').writeFileSync('out/j.xml', ${JSON.stringify(xml)});process.exit(1)`];
  const r = await junitTests({ argv, reportPath: 'out/j.xml', env: { GATE_PROBE: 'yes' } }).run(ctx(cwd));
  assert.match(r.output, /1 test file\(s\) newly red \(of 1 red, 2 cases\):\ntests\/A\.php\n/);
});

test('presets: compile is the only blocking phase; step names are unique', () => {
  for (const config of [laravel({ repo: 'x' }), nextjs({ repo: 'y' })]) {
    assert.deepEqual(config.phases.filter((p) => p.blocking).map((p) => p.name), ['compile']);
    assert.equal(config.phases[0].name, 'compile');
    const names = planned(config).map((s) => s.name);
    assert.equal(new Set(names).size, names.length, names.join(','));
    for (const n of ['compile', 'format', 'no_debug_output', 'secret_scan', 'confidentiality', 'fleet_conformance', 'test', 'deps_audit']) assert.ok(names.includes(n), n);
  }
});

test('laravel: a frontend build joins the blocking compile phase; opt-in skips unless set', async () => {
  const config = laravel({ repo: 'x', assets: [['npm', 'ci'], ['npm', 'run', 'build']] });
  assert.deepEqual(config.phases[0].steps.map((s) => s.name), ['deps', 'compile', 'frontend_build']);
  assert.equal(config.phases[0].blocking, true);
  assert.deepEqual(laravel({ repo: 'x' }).phases[0].steps.map((s) => s.name), ['deps', 'compile']);
  const optIn = laravel({ repo: 'x', assets: [[node, '-e', '0']], assetsOptIn: 'QUALITY_FULL' }).phases[0].steps[2];
  assert.equal((await optIn.run({ cwd: tempDir(), env: {} })).status, 'skip');
  assert.equal((await optIn.run({ cwd: tempDir(), env: { QUALITY_FULL: '0' } })).status, 'skip');
  assert.equal((await optIn.run({ cwd: tempDir(), env: { QUALITY_FULL: '1' } })).status, 'ok');
});

test('laravel no_debug_output pattern', () => {
  const step = planned(laravel({ repo: 'x' })).find((s) => s.name === 'no_debug_output');
  assert.ok(step);
  const re = /(?<![\w>:$])(dd|dump|var_dump|ray|print_r)\s*\(|->(dd|dump)\(\)/;
  for (const s of ['dd($x);', '  dump($a)', 'var_dump($y)', '$q->dd()', 'ray($z)']) assert.ok(re.test(s), s);
  for (const s of ['$this->addDays(1)', 'Schema::dump(', 'odd($x)', '$dump($x)', 'redump(1)']) assert.ok(!re.test(s), s);
});

test('phpLint: clean files pass, a syntax error fails', async (t) => {
  if ((await run(['php', '-v'])).code !== 0) return t.skip('php not installed');
  if ((await run(['composer', '--version'])).code !== 0) return t.skip('composer not installed');
  const composer = JSON.stringify({ name: 'acme/app', description: 'x', license: 'proprietary', require: {} });
  const good = gitRepo({ 'composer.json': composer, 'app/A.php': '<?php\nclass A {}\n' });
  const r = await phpLint().run(ctx(good.dir));
  assert.equal(r.status, 'ok', r.output);
  const bad = gitRepo({ 'composer.json': composer, 'app/A.php': '<?php\nclass A {\n' });
  const r2 = await phpLint().run(ctx(bad.dir));
  assert.equal(r2.status, 'error');
  assert.match(r2.output, /app\/A\.php/);
});
