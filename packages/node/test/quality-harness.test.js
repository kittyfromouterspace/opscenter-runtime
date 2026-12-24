// What the OpsCenter coding-agent harness needs from a non-Elixir gate
// (ops-center-agent GateRunner): the report in the dir it computes, an
// ExUnit-style test count in the `test` summary, a report that is never
// stale, and steps that run on a clean checkout without a developer's .env.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, readFileSync, realpathSync, symlinkSync, utimesSync, writeFileSync } from 'node:fs';
import { delimiter, join } from 'node:path';
import { resolveLogDir, defaultLogDir, tmpRoot } from '../src/quality/logdir.js';
import { runGate } from '../src/quality/gate.js';
import * as report from '../src/quality/report.js';
import { junitTests, shellSyntax, composerAudit, junitSummary } from '../src/quality/steps.js';
import { laravel, pintFormat, composerDeps, laravelTestPreparer, ENV_MARK } from '../src/quality/presets/laravel.js';
import { planned } from '../src/quality/gate.js';
import { run } from '../src/quality/shell.js';
import { gitRepo, step } from './quality-helpers.js';
import { tempDir } from './helpers.js';

const node = process.execPath;
const ctx = (cwd, extra = {}) => ({ cwd, env: process.env, logDir: tempDir(), ...extra });
const EXUNIT = /(\d+)\s+tests?,\s+(\d+)\s+failures?/; // OpsCenterAgent.ExUnitSummary

/** A dir with fake executables (name -> shell script body) for PATH. */
function fakeBin(scripts) {
  const dir = tempDir();
  for (const [name, body] of Object.entries(scripts)) {
    const f = join(dir, name);
    writeFileSync(f, `#!/bin/sh\n${body}\n`);
    chmodSync(f, 0o755);
  }
  return dir;
}
const withPath = (bin, env = process.env) => ({ ...env, PATH: `${bin}${delimiter}${env.PATH}` });
const hasErl = () => run(['erl', '-version']).then((r) => r.code === 0);
const hasElixir = () => run(['elixir', '--version']).then((r) => r.code === 0);

// --- log dir ---------------------------------------------------------------

test('log dir: QUALITY_GATE_LOG_DIR wins and counts as exact', async () => {
  const r = await resolveLogDir('/x/app', { env: { QUALITY_GATE_LOG_DIR: '/tmp/handed-over' } });
  assert.deepEqual(r, { dir: '/tmp/handed-over', exact: true, source: 'QUALITY_GATE_LOG_DIR' });
});

test('log dir: with erl it equals OpsCenter.Runtime.QualityGate.default_log_dir', async (t) => {
  if (!(await hasErl()) || !(await hasElixir())) return t.skip('erl/elixir not installed');
  const cwd = tempDir();
  const tmp = tempDir();
  const env = { ...process.env, TMPDIR: tmp, QUALITY_GATE_LOG_DIR: '' };
  // The harness's own formula, evaluated by Elixir.
  const want = execFileSync('elixir', ['-e', `abs = Path.expand(${JSON.stringify(cwd)}); hash = abs |> :erlang.phash2(0x100000000) |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(8, "0"); IO.write(Path.join([System.tmp_dir!(), "quality-gate", "#{Path.basename(abs)}-#{hash}"]))`], { env }).toString();
  const got = await resolveLogDir(cwd, { env });
  assert.equal(got.dir, want);
  assert.equal(got.exact, true);
  assert.equal(got.source, 'erl');
});

test('log dir: without erl a sha1 fallback, marked inexact', async () => {
  const env = { PATH: fakeBin({}), TMPDIR: '/tmp' }; // no erl on PATH
  const r = await resolveLogDir('/srv/app', { env });
  assert.equal(r.exact, false);
  assert.equal(r.source, 'fallback');
  assert.match(r.dir, /^\/tmp\/quality-gate\/app-[0-9a-f]{8}$/);
});

test('log dir: tmp root follows System.tmp_dir! (TMPDIR, TEMP, TMP, /tmp; writable dirs only)', () => {
  const a = tempDir();
  assert.equal(tmpRoot({ TMPDIR: a }), a);
  assert.equal(tmpRoot({ TMPDIR: '/does/not/exist', TEMP: a }), a);
  assert.equal(tmpRoot({ TMPDIR: `${a}/` }), a);
  const file = join(a, 'not-a-dir');
  writeFileSync(file, '');
  assert.equal(tmpRoot({ TMPDIR: file, TEMP: a }), a);
  assert.equal(tmpRoot({}), '/tmp');
});

test('defaultLogDir stays a sync helper for callers that cannot await (fallback formula)', () => {
  assert.match(defaultLogDir('/srv/app', { TMPDIR: '/tmp', QUALITY_GATE_LOG_DIR: '' }), /^\/tmp\/quality-gate\/app-[0-9a-f]{8}$/);
  assert.equal(defaultLogDir('/srv/app', { QUALITY_GATE_LOG_DIR: '/h' }), '/h');
});

// --- the test count the harness reads ----------------------------------------

test('junitSummary: ExUnit-style line from JUnit counts (failures include errors)', () => {
  const xml = '<testsuites><testsuite tests="12" failures="1" errors="2" skipped="3" warnings="1"></testsuite></testsuites>';
  const s = junitSummary(xml);
  assert.equal(s, '12 tests, 3 failures (2 errors, 3 skipped, 1 warnings)');
  assert.deepEqual(EXUNIT.exec(s).slice(1, 3), ['12', '3']);
  assert.equal(junitSummary('<testsuites><testsuite tests="4" failures="0"></testsuite></testsuites>'), '4 tests, 0 failures');
  // No suite totals: count the cases.
  assert.equal(junitSummary('<testsuites><testsuite><testcase/><testcase><failure/></testcase></testsuite></testsuites>'), '2 tests, 1 failures');
});

test('junitTests: the summary is the ExUnit line, green or red; an absolute report path works', async () => {
  const cwd = tempDir();
  const logDir = tempDir();
  const out = join(logDir, 'junit.xml');
  const write = (xml, code) => [node, '-e', `require('fs').writeFileSync(${JSON.stringify(out)}, ${JSON.stringify(xml)});process.exit(${code})`];
  const green = await junitTests({ argv: write('<testsuites><testsuite tests="2" failures="0"><testcase file="a"/><testcase file="a"/></testsuite></testsuites>', 0), reportPath: out }).run(ctx(cwd, { logDir }));
  assert.equal(green.status, 'ok');
  assert.equal(green.summary, '2 tests, 0 failures');
  assert.match(green.output, /^2 tests, 0 failures$/m);
  const red = await junitTests({ argv: write('<testsuites><testsuite tests="2" failures="1"><testcase file="a"/><testcase file="b"><failure/></testcase></testsuite></testsuites>', 1), reportPath: out }).run(ctx(cwd, { logDir }));
  assert.equal(red.status, 'error');
  assert.equal(red.summary, '2 tests, 1 failures');
});

test('junitTests: argv and reportPath may be functions of ctx (report under the log dir)', async () => {
  const cwd = tempDir();
  const logDir = tempDir();
  const s = junitTests({
    reportPath: (c) => join(c.logDir, 'j.xml'),
    argv: (c) => [node, '-e', `require('fs').writeFileSync(${JSON.stringify(join(logDir, 'j.xml'))}, '<testsuites><testsuite tests="1" failures="0"><testcase file="a"/></testsuite></testsuites>')`],
  });
  const r = await s.run(ctx(cwd, { logDir }));
  assert.equal(r.status, 'ok', r.output);
  assert.equal(existsSync(join(cwd, 'j.xml')), false);
});

test('junitTests: prepare runs first; files it reports are removed afterwards, even when tests fail', async () => {
  const cwd = tempDir();
  const logDir = tempDir();
  let sawFile = false;
  const s = junitTests({
    reportPath: join(logDir, 'j.xml'),
    prepare: async (c) => {
      writeFileSync(join(c.cwd, 'hot'), 'http://localhost:5173');
      return { made: ['hot'], log: 'wrote hot' };
    },
    argv: [node, '-e', `const fs=require('fs'); if(!fs.existsSync('hot')) process.exit(7); fs.writeFileSync(${JSON.stringify(join(logDir, 'j.xml'))}, '<testsuites><testsuite tests="1" failures="1"><testcase file="a"><failure/></testcase></testsuite></testsuites>'); process.exit(1)`],
  });
  const r = await s.run(ctx(cwd, { logDir }));
  sawFile = r.summary === '1 tests, 1 failures';
  assert.ok(sawFile, r.output);
  assert.match(r.output, /wrote hot/);
  assert.equal(existsSync(join(cwd, 'hot')), false);
});

test('report: a step summary is written for every status when the step gives one', async () => {
  const logDir = tempDir();
  const r = await report.build(
    { status: 'ok', logDir, results: { test: { status: 'ok', output: 'lots', summary: '5 tests, 0 failures', durationMs: 1 } } },
    { cwd: logDir, cmd: async () => ({ code: 0, output: '' }) }
  );
  assert.equal(r.steps[0].summary, '5 tests, 0 failures');
  assert.deepEqual(r.cache, {});
});

test('attest: the description carries the step counts and the test count', async () => {
  const logDir = tempDir();
  const SHA = 'b'.repeat(40);
  const cmd = async (argv) => {
    if (argv[1] === 'rev-parse') return { code: 0, output: SHA };
    if (argv[1] === 'status') return { code: 0, output: '' };
    if (argv[1] === 'branch') return { code: 0, output: 'origin/main' };
    cmd.gh = argv;
    return { code: 0, output: '' };
  };
  await report.write({ status: 'ok', logDir, results: { test: { status: 'ok', summary: '3041 tests, 0 failures (17 skipped)', durationMs: 1 }, format: { status: 'ok', durationMs: 1 } } }, { cwd: logDir, cmd });
  await report.attest(logDir, { cwd: logDir, cmd });
  const desc = cmd.gh.find((a) => a.startsWith('description='));
  assert.equal(desc, 'description=gate ok: 2 steps (2 ok, 0 warning, 0 error, 0 skip), 3041 tests');
});

// --- the run never leaves a stale verdict -----------------------------------

test('runGate with ownReport removes the previous gate-report.json before any step runs', async () => {
  const logDir = tempDir();
  writeFileSync(join(logDir, 'gate-report.json'), '{"status":"ok"}');
  let seen = null;
  const config = { phases: [{ name: 'a', steps: [step('probe', () => ({ status: 'ok', output: (seen = existsSync(join(logDir, 'gate-report.json'))) ? 'stale' : 'gone' }))] }] };
  await runGate(config, { cwd: tempDir(), logDir, ownReport: true });
  assert.equal(seen, false);
});

test('a step gets ctx.logDir', async () => {
  const logDir = tempDir();
  let got;
  await runGate({ phases: [{ name: 'a', steps: [step('p', () => ((got = 1), { status: 'ok', output: 'x' }))] }] }, { cwd: tempDir(), logDir });
  const s = { name: 'q', run: async (c) => ({ status: 'ok', output: c.logDir }) };
  const r = await runGate({ phases: [{ name: 'a', steps: [s] }] }, { cwd: tempDir(), logDir });
  assert.equal(r.results.q.output, logDir);
  assert.equal(got, 1);
});

// --- steps ported from the shell gate ------------------------------------------

test('shell_syntax: sh -n / bash -n by shebang over bin/* and scripts/*.sh', async () => {
  const { dir } = gitRepo({
    'bin/ok': '#!/bin/sh\necho hi\n',
    'scripts/good.sh': '#!/usr/bin/env bash\nif true; then echo y; fi\n',
    'scripts/notes.txt': 'not a script',
    'bin/data.json': '{}',
  });
  const good = await shellSyntax().run(ctx(dir));
  assert.equal(good.status, 'ok', good.output);
  assert.match(good.output, /2 shell scripts checked/);
  writeFileSync(join(dir, 'scripts/bad.sh'), '#!/bin/bash\nif then fi fi\n');
  const bad = await shellSyntax().run(ctx(dir));
  assert.equal(bad.status, 'error');
  assert.match(bad.output, /BAD bash -n scripts\/bad\.sh/);
});

const auditJson = (ids) => JSON.stringify({ advisories: { 'vendor/pkg': ids.map((id) => ({ advisoryId: id, severity: 'high', title: `t ${id}` })) } });

test('composer audit with a baseline: none ok, known only warning, anything new error, no JSON error', async () => {
  const cwd = tempDir();
  mkdirSync(join(cwd, 'q'));
  writeFileSync(join(cwd, 'q/base.txt'), '# known\nPKSA-1 # old\nPKSA-2\n');
  const step = (json, code = 1) => composerAudit({ baseline: 'q/base.txt', cmd: async () => ({ code, output: json }) });
  assert.equal((await step(auditJson([]), 0).run(ctx(cwd))).status, 'ok');
  const known = await step(auditJson(['PKSA-1', 'PKSA-2'])).run(ctx(cwd));
  assert.equal(known.status, 'warning');
  assert.match(known.summary, /0 new advisories, 2 known/);
  const fresh = await step(auditJson(['PKSA-1', 'PKSA-9'])).run(ctx(cwd));
  assert.equal(fresh.status, 'error');
  assert.match(fresh.output, /NEW vendor\/pkg high PKSA-9/);
  assert.equal((await step('Composer could not resolve').run(ctx(cwd))).status, 'error');
});

test('composer audit runs with --locked and --format=json; noDev adds --no-dev', async () => {
  const calls = [];
  const cmd = async (argv) => (calls.push(argv), { code: 0, output: auditJson([]) });
  await composerAudit({ cmd }).run(ctx(tempDir()));
  await composerAudit({ cmd, noDev: true }).run(ctx(tempDir()));
  assert.ok(calls[0].includes('--locked') && calls[0].includes('--format=json'));
  assert.ok(!calls[0].includes('--no-dev'));
  assert.ok(calls[1].includes('--no-dev'));
});

test('composer audit: npm production audit joins in when package-lock.json exists', async () => {
  const cwd = tempDir();
  writeFileSync(join(cwd, 'package-lock.json'), '{}');
  const cmd = async (argv) => (argv[0] === 'npm' ? { code: 1, output: '{"vulnerabilities":{}}' } : { code: 0, output: auditJson([]) });
  const r = await composerAudit({ cmd, npm: true }).run(ctx(cwd));
  assert.equal(r.status, 'error');
  assert.match(r.output, /npm: high\/critical advisories in production dependencies/);
});

test('format (Pint): an error by default like mix format; warnOnly opt-out; QUALITY_FORMAT_BASE checks a diff', async () => {
  const { dir } = gitRepo({ 'vendor/bin/pint': `#!/bin/sh\necho "$@" > "${'$'}PINT_ARGS"\nexit ${'$'}{PINT_EXIT:-0}\n` });
  chmodSync(join(dir, 'vendor/bin/pint'), 0o755);
  const argsFile = join(tempDir(), 'args');
  const env = { ...process.env, PINT_ARGS: argsFile, PINT_EXIT: '1' };
  const strict = await pintFormat().run({ cwd: dir, env });
  assert.equal(strict.status, 'error');
  assert.equal(readFileSync(argsFile, 'utf8').trim(), '--test');
  assert.equal((await pintFormat({ warnOnly: true }).run({ cwd: dir, env })).status, 'warning');
  await pintFormat().run({ cwd: dir, env: { ...env, QUALITY_FORMAT_BASE: 'origin/main' } });
  assert.equal(readFileSync(argsFile, 'utf8').trim(), '--test --diff=origin/main');
  assert.equal((await pintFormat().run({ cwd: tempDir(), env })).status, 'error'); // no vendor/bin/pint
});

test('deps (composer install): skipped work when vendor is newer than the lock; installs otherwise', async () => {
  const cwd = tempDir();
  const bin = fakeBin({ composer: `echo "$@" >> "${'$'}COMPOSER_CALLS"; mkdir -p vendor; touch vendor/autoload.php` });
  const calls = join(tempDir(), 'calls');
  const env = withPath(bin, { ...process.env, COMPOSER_CALLS: calls });
  writeFileSync(join(cwd, 'composer.lock'), '{}');
  const first = await composerDeps().run({ cwd, env });
  assert.equal(first.status, 'ok', first.output);
  assert.match(readFileSync(calls, 'utf8'), /^install --no-interaction --no-progress/m);
  const later = new Date(Date.now() + 60_000);
  utimesSync(join(cwd, 'vendor/autoload.php'), later, later);
  writeFileSync(calls, '');
  const second = await composerDeps().run({ cwd, env });
  assert.equal(second.status, 'ok');
  assert.match(second.output, /up to date/);
  assert.equal(readFileSync(calls, 'utf8'), '');
});

// --- the laravel preset ---------------------------------------------------------

test('laravel preset: deps and compile block; shell_syntax present; one test step named test', () => {
  const cfg = laravel({ repo: 'example_app' });
  const blocking = cfg.phases.filter((p) => p.blocking).flatMap((p) => p.steps.map((s) => s.name));
  assert.deepEqual(blocking, ['deps', 'compile']);
  const names = planned(cfg).map((s) => s.name);
  for (const n of ['format', 'shell_syntax', 'no_debug_output', 'secret_scan', 'test', 'deps_audit']) assert.ok(names.includes(n), n);
  assert.equal(names.filter((n) => n === 'test').length, 1);
});

test('laravel preset: the test env needs no .env (throwaway APP_KEY, sqlite in memory), app keys merge over it', () => {
  const a = laravel({ repo: 'example_app', testEnv: { CASHIER_CURRENCY: 'eur' } });
  const b = laravel({ repo: 'example_app' });
  const envA = planned(a).find((s) => s.name === 'test').testEnv();
  const envB = planned(b).find((s) => s.name === 'test').testEnv();
  assert.equal(envA.APP_ENV, 'testing');
  assert.equal(envA.DB_CONNECTION, 'sqlite');
  assert.equal(envA.DB_DATABASE, ':memory:');
  assert.match(envA.APP_KEY, /^base64:[A-Za-z0-9+/]{43}=$/);
  assert.notEqual(envA.APP_KEY, envB.APP_KEY);
  assert.equal(envA.CASHIER_CURRENCY, 'eur');
  assert.equal(envA.BROADCAST_CONNECTION, 'log');
  assert.equal(envA.BROADCAST_DRIVER, 'log');
  assert.equal(envA.FILESYSTEM_DISK, 'local');
  assert.equal(envB.CASHIER_CURRENCY, undefined);
});

test('laravel preset: Pest runs in parallel with JUnit under the log dir; serial when asked', () => {
  const t = (o) => planned(laravel({ repo: 'example_app', ...o })).find((s) => s.name === 'test');
  const argv = t({ parallel: true }).argvFor({ cwd: '/r', env: {}, logDir: '/l' });
  assert.ok(argv.includes('--parallel'));
  assert.ok(argv.join(' ').includes('--log-junit /l/test-junit.xml'));
  const serial = t({ parallel: true }).argvFor({ cwd: '/r', env: { QUALITY_TEST_SERIAL: '1' }, logDir: '/l' });
  assert.ok(!t({}).argvFor({ cwd: tempDir(), env: {}, logDir: '/l' }).includes('--parallel')); // auto: no paratest installed
  assert.ok(!serial.includes('--parallel'));
});

// --- the CLI the app's scripts/quality.sh calls ----------------------------------

import { execFile } from 'node:child_process';
import { fileURLToPath } from 'node:url';
const BIN = fileURLToPath(new URL('../bin/opscenter-quality.js', import.meta.url));
const cli = (cwd, args, env = {}) =>
  new Promise((res) => execFile(node, [BIN, ...args], { cwd, env: { ...process.env, CI: '', ...env } }, (err, stdout, stderr) => res({ code: err ? err.code : 0, out: stdout + stderr })));

const PROFILE_CONFIG = `export default ({ steps }) => ({
  repo: 'example_app',
  profiles: { precommit: ['lint'] },
  phases: [
    { name: 'compile', blocking: true, steps: [steps.command('compile', [process.execPath, '-e', 'require("fs").writeFileSync("compiled", "y")'])] },
    { name: 'dev', steps: [steps.command('lint', [process.execPath, '-e', '0'])] },
  ],
});
`;

test('CLI: QUALITY_GATE_LOG_DIR is where the report goes; precommit runs its subset and writes no report', async () => {
  const { dir } = gitRepo({ 'quality.config.mjs': PROFILE_CONFIG });
  const logDir = tempDir();
  const pre = await cli(dir, ['precommit'], { QUALITY_GATE_LOG_DIR: logDir });
  assert.equal(pre.code, 0, pre.out);
  assert.equal(existsSync(join(dir, 'compiled')), false);
  assert.equal(existsSync(join(logDir, 'gate-report.json')), false);
  const gate = await cli(dir, ['gate'], { QUALITY_GATE_LOG_DIR: logDir });
  assert.equal(gate.code, 0, gate.out);
  assert.ok(existsSync(join(logDir, 'gate-report.json')));
  assert.match(gate.out, new RegExp(`report: ${logDir}/gate-report.json`));
  assert.equal((await cli(dir, ['nope-profile'])).code, 2);
});

test('CLI: without erl or QUALITY_GATE_LOG_DIR the gate warns that the harness will not find the report', async () => {
  const { dir } = gitRepo({ 'quality.config.mjs': PROFILE_CONFIG });
  const bin = fakeBin({ git: `exec ${JSON.stringify(execFileSync('sh', ['-c', 'command -v git']).toString().trim())} "$@"` });
  const gate = await cli(dir, ['gate'], { PATH: bin, QUALITY_GATE_LOG_DIR: '' });
  assert.match(gate.out, /warning: erl not found[\s\S]*harness won't find/);
});

// --- secret_scan over history (opt-in) ----------------------------------------

import { secretScan } from '../src/quality/steps.js';

test('secret_scan history: a key removed from the tree is still found in history; a worktree is scanned, not skipped', async (t) => {
  if ((await run(['gitleaks', 'version'])).code === 127) return t.skip('gitleaks not installed');
  const { randomBytes } = await import('node:crypto');
  const token = 'ghp_' + randomBytes(27).toString('base64').replace(/[^A-Za-z0-9]/g, 'x').slice(0, 36);
  const repo = gitRepo({ '.gitleaks.toml': '[extend]\nuseDefault = true\n', 'k.env': `GITHUB_TOKEN=${token}\n` });
  repo.git('rm', '-q', 'k.env');
  repo.git('commit', '-qm', 'remove');
  const env = { ...process.env };
  assert.equal((await secretScan().run({ cwd: repo.dir, env })).status, 'ok');
  const hist = await secretScan({ history: true }).run({ cwd: repo.dir, env });
  assert.equal(hist.status, 'error', hist.output);
  assert.ok(!hist.output.includes(token), 'secret must be redacted');
  // A linked worktree: .git is a file pointing at the main repo.
  const wt = join(tempDir(), 'wt');
  repo.git('worktree', 'add', '-q', wt);
  const inWt = await secretScan({ history: true }).run({ cwd: wt, env });
  assert.equal(inWt.status, 'error', inWt.output);
  assert.doesNotMatch(inWt.output, /0 commits scanned/);
});

test('secret_scan history: zero commits scanned is a failure, not a clean scan', async () => {
  const bin = fakeBin({ gitleaks: 'case "$1" in version) echo 8.0.0;; git) echo "INF 0 commits scanned."; echo "INF no leaks found";; dir) echo "INF no leaks found";; esac; exit 0' });
  const { dir } = gitRepo({ '.gitleaks.toml': '[extend]\nuseDefault = true\n', 'a.md': 'x' });
  const r = await secretScan({ history: true }).run({ cwd: dir, env: withPath(bin) });
  assert.equal(r.status, 'error');
  assert.match(r.output, /0 commits/);
});


// --- a checkout's .env never reaches the suite --------------------------------

// A fake php: `artisan config:clear` succeeds; `-r` (the self-check) passes
// when QG_SCRATCH_ENV is the marked scratch file and FAKE_SELFCHECK isn't "bad".
const fakePhp = () =>
  fakeBin({
    php: `if [ "$1" = artisan ]; then exit 0; fi
if [ "$1" = -r ]; then
  if [ "$FAKE_SELFCHECK" = bad ]; then echo "loaded /x/.env, not the scratch env file"; exit 1; fi
  head -n1 "$QG_SCRATCH_ENV" | grep -q 'written by opscenter-quality' && { echo ok; exit 0; }
  echo "scratch file not marked"; exit 1
fi
exit 0`,
  });

function laravelCheckout() {
  const cwd = tempDir();
  writeFileSync(join(cwd, 'artisan'), '');
  mkdirSync(join(cwd, 'bootstrap'));
  writeFileSync(join(cwd, 'bootstrap/app.php'), '');
  writeFileSync(join(cwd, '.env'), 'APP_URL=https://real.example\nSOME_API_KEY=YOUR_API_KEY\n');
  return cwd;
}

test('laravel test env: an empty marked .env.<APP_ENV> is written for the run, self-checked, and removed after', async () => {
  const cwd = laravelCheckout();
  const env = withPath(fakePhp(), { ...process.env, APP_ENV: 'testing' });
  const p = await laravelTestPreparer()({ cwd, env });
  assert.ok(!p.error, p.log);
  assert.ok(p.made.includes('.env.testing'));
  assert.equal(readFileSync(join(cwd, '.env.testing'), 'utf8'), `${ENV_MARK}\n`);
  assert.match(p.log, /env self-check: ok/);
  // Through junitTests: removed after the run, even a red one.
  const logDir = tempDir();
  const s = junitTests({
    reportPath: join(logDir, 'j.xml'),
    env: { APP_ENV: 'testing', PATH: env.PATH },
    prepare: laravelTestPreparer(),
    argv: [node, '-e', `require('fs').writeFileSync(${JSON.stringify(join(logDir, 'j.xml'))}, '<testsuites><testsuite tests="1" failures="1"><testcase file="a"><failure/></testcase></testsuite></testsuites>'); process.exit(1)`],
  });
  const r = await s.run({ cwd, env, logDir });
  assert.equal(r.status, 'error');
  assert.equal(existsSync(join(cwd, '.env.testing')), false);
  assert.ok(existsSync(join(cwd, '.env')), 'the checkout .env is never touched');
});

test('laravel test env: a developer .env.testing is refused and left alone; a marked leftover is reused', async () => {
  const cwd = laravelCheckout();
  const env = withPath(fakePhp(), { ...process.env, APP_ENV: 'testing' });
  writeFileSync(join(cwd, '.env.testing'), 'MINE=1\n');
  const p = await laravelTestPreparer()({ cwd, env });
  assert.equal(p.error, true);
  assert.match(p.log, /a local \.env\.testing exists.*move it aside/s);
  assert.deepEqual(p.made, []);
  assert.equal(readFileSync(join(cwd, '.env.testing'), 'utf8'), 'MINE=1\n');
  writeFileSync(join(cwd, '.env.testing'), `${ENV_MARK}\n`);
  const again = await laravelTestPreparer()({ cwd, env });
  assert.ok(!again.error, again.log);
  assert.ok(again.made.includes('.env.testing'));
});

test('laravel test env: a failed self-check fails the step; expected config travels to it', async () => {
  const cwd = laravelCheckout();
  const bin = fakeBin({ php: `if [ "$1" = -r ]; then echo "$QG_EXPECT"; exit 1; fi; exit 0` });
  const env = withPath(bin, { ...process.env, APP_ENV: 'testing' });
  const p = await laravelTestPreparer({ expectConfig: { 'app.domain': 'localhost' } })({ cwd, env });
  assert.equal(p.error, true);
  assert.match(p.log, /env self-check failed: \{"app.domain":"localhost"\}/);
  assert.ok(p.made.includes('.env.testing'), 'the scratch file is still cleaned up');
  const bad = await laravelTestPreparer()({ cwd, env: withPath(fakePhp(), { ...process.env, APP_ENV: 'testing', FAKE_SELFCHECK: 'bad' }) });
  assert.equal(bad.error, true);
});

test('laravel test env: without APP_ENV no scratch file (isolatedTestEnv: false)', async () => {
  const cwd = laravelCheckout();
  const env = withPath(fakePhp(), { ...process.env, APP_ENV: '' });
  const p = await laravelTestPreparer()({ cwd, env });
  assert.ok(!p.error);
  assert.deepEqual(p.made, []);
  assert.equal(existsSync(join(cwd, '.env.testing')), false);
  assert.equal(existsSync(join(cwd, '.env.')), false);
});

test('laravel preset: its test step prepares with the scratch env and passes expectConfig', async () => {
  const cwd = laravelCheckout();
  const bin = fakeBin({ php: `if [ "$1" = -r ]; then echo "$QG_EXPECT"; exit 1; fi; exit 0` });
  const t = planned(laravel({ repo: 'example_app', expectConfig: { 'app.domain': 'localhost' } })).find((s) => s.name === 'test');
  const p = await t.prepare({ cwd, env: withPath(bin, { ...process.env, ...t.testEnv() }) });
  assert.equal(p.error, true);
  assert.match(p.log, /\{"app.domain":"localhost"\}/);
  assert.ok(p.made.includes('.env.testing'));
});

// --- the harness hashes the path as given, Node resolves symlinks ---------------

test('log dir: $PWD (unresolved) wins over a realpath cwd when both are the same directory', async () => {
  const real = tempDir();
  const link = join(tempDir(), 'checkout-link');
  symlinkSync(real, link);
  const base = { PATH: fakeBin({}), TMPDIR: '/tmp', QUALITY_GATE_LOG_DIR: '' };
  const viaLink = await resolveLogDir(realpathSync(real), { env: { ...base, PWD: link } });
  assert.match(viaLink.dir, /\/checkout-link-[0-9a-f]{8}$/);
  assert.equal(defaultLogDir(realpathSync(real), { ...base, PWD: link }), viaLink.dir);
  const elsewhere = await resolveLogDir(realpathSync(real), { env: { ...base, PWD: tempDir() } });
  assert.doesNotMatch(elsewhere.dir, /checkout-link/);
  const missing = await resolveLogDir(realpathSync(real), { env: { ...base, PWD: '/does/not/exist' } });
  assert.equal(missing.dir, elsewhere.dir);
});

test('log dir: through a symlinked checkout it still equals the harness formula on the path as given', async (t) => {
  if (!(await hasErl()) || !(await hasElixir())) return t.skip('erl/elixir not installed');
  const real = tempDir();
  const link = join(tempDir(), 'linked-é');
  symlinkSync(real, link);
  const env = { ...process.env, TMPDIR: tempDir(), QUALITY_GATE_LOG_DIR: '', PWD: link };
  const want = execFileSync('elixir', ['-e', `abs = Path.expand(${JSON.stringify(link)}); hash = abs |> :erlang.phash2(0x100000000) |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(8, "0"); IO.write(Path.join([System.tmp_dir!(), "quality-gate", "#{Path.basename(abs)}-#{hash}"]))`], { env }).toString();
  assert.equal((await resolveLogDir(realpathSync(real), { env })).dir, want);
});
