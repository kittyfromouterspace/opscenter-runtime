import { test } from 'node:test';
import assert from 'node:assert/strict';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { confidentiality } from '../src/quality/confidentiality.js';
import { noDebugOutput, fleetConformance, licenseCheck, secretScan } from '../src/quality/steps.js';
import { gitRepo } from './quality-helpers.js';
import { tempDir } from './helpers.js';

const env = (extra = {}) => ({ PATH: process.env.PATH, ...extra });

test('confidentiality: built-in rules', async () => {
  const { dir } = gitRepo({
    'a.txt': 'server at 8.8.4.4 and 10.0.0.1 and 192.0.2.7 fine\nversion 1.2.3.4.5 fine\n',
    'b.txt': 'public 93.184.216.34 here\n',
    'c.txt': 'path /home/alice/x and /home/app/y\n',
    '.serena/notes.md': 'x',
    'data.sqlite': 'x',
  });
  const r = await confidentiality().run({ cwd: dir, env: env({ OPS_CENTER_DENYLIST: 'nothing-matches' }) });
  assert.equal(r.status, 'error');
  assert.match(r.output, /b\.txt:1: public IPv4 literal/);
  assert.match(r.output, /c\.txt:1: home-directory path/);
  assert.match(r.output, /\.serena\/notes\.md: tracked agent\/session file/);
  assert.match(r.output, /data\.sqlite: tracked local database file/);
  assert.doesNotMatch(r.output, /a\.txt/);
});

test('confidentiality: denylist hits by number only; allowlist exceptions', async () => {
  const { dir, git } = gitRepo({ 'x.md': 'we run AcmeCorp internal\n', 'ok.md': 'clean\n' });
  const r = await confidentiality().run({ cwd: dir, env: env({ OPS_CENTER_DENYLIST: '# comment\nfoo\nacmecorp' }) });
  assert.match(r.output, /x\.md:1: denylist pattern #2/);
  assert.doesNotMatch(r.output, /AcmeCorp/);
  writeFileSync(join(dir, 'config.txt'), '');
  const { mkdirSync } = await import('node:fs');
  mkdirSync(join(dir, 'config'), { recursive: true });
  writeFileSync(join(dir, 'config/confidentiality_allowlist.txt'), 'path x.md  # vendored\n');
  git('add', '-A');
  const r2 = await confidentiality().run({ cwd: dir, env: env({ OPS_CENTER_DENYLIST: 'acmecorp' }) });
  assert.equal(r2.status, 'ok', r2.output);
});

test('confidentiality: no denylist warns locally and fails in CI; off for private repos', async () => {
  const { dir } = gitRepo({ 'a.md': 'clean\n' });
  assert.equal((await confidentiality().run({ cwd: dir, env: env() })).status, 'warning');
  assert.equal((await confidentiality().run({ cwd: dir, env: env({ CI: 'true' }) })).status, 'error');
  const off = await confidentiality({ denylist: false }).run({ cwd: dir, env: env({ CI: 'true' }) });
  assert.equal(off.status, 'ok');
  assert.equal((await confidentiality().run({ cwd: dir, env: env({ OPS_CENTER_DENYLIST: '(' }) })).status, 'error');
});

test('no_debug_output: new hits fail, allowlisted debt passes', async () => {
  const { dir, git } = gitRepo({ 'src/a.ts': 'const x = 1;\nconsole.log(x);\n', 'test/t.ts': 'console.log(1)\n' });
  const s = noDebugOutput({ pattern: /console\.log\(/, roots: ['src'], exts: ['.ts'] });
  const r = await s.run({ cwd: dir });
  assert.equal(r.status, 'error');
  assert.match(r.output, /src\/a\.ts:2: console\.log\(x\);/);
  assert.doesNotMatch(r.output, /test\/t\.ts/);
  const { mkdirSync } = await import('node:fs');
  mkdirSync(join(dir, 'config'));
  writeFileSync(join(dir, 'config/quality_allowlist.txt'), '# debt\nno_debug_output:src/a.ts\n');
  git('add', '-A');
  assert.equal((await s.run({ cwd: dir })).status, 'ok');
});

test('no_debug_output: commented-out lines are not output', async () => {
  const { dir } = gitRepo({ 'app/A.php': "<?php\n// dd($x);\n    # dump($y)\n * dump($z) in a docblock\n/* var_dump($q) */\n$a = 1; // dd($b) trailing comment still counts\n" });
  const r = await noDebugOutput({ pattern: /(?<![\w>:$])(dd|dump|var_dump)\s*\(/, roots: ['app'], exts: ['.php'] }).run({ cwd: dir });
  assert.equal(r.status, 'error');
  assert.match(r.output, /app\/A\.php:6:/);
  assert.doesNotMatch(r.output, /A\.php:[2-5]:/);
});

test('fleet_conformance: skip without manifest; errors and warnings with one', async () => {
  const none = gitRepo({ 'a': 'x' });
  assert.equal((await fleetConformance().run({ cwd: none.dir })).status, 'skip');
  const good = gitRepo({
    '.opscenter/repo.json': JSON.stringify({ schema: 1, name: 'shop', gate: { command: 'scripts/quality.sh gate', fix_command: 'scripts/quality.sh fix' }, docs: { agents: 'AGENTS.md' }, conventions: ['no_git_hooks', 'no_file_backlog'] }),
    'AGENTS.md': 'Run `scripts/quality.sh gate` before pushing.\n',
  });
  assert.equal((await fleetConformance().run({ cwd: good.dir })).status, 'ok');
  const bad = gitRepo({
    '.opscenter/repo.json': JSON.stringify({ schema: 2, gate: { command: 'x gate' }, docs: { agents: 'AGENTS.md', missing: 'nope.md' }, conventions: ['typo'] }),
    'AGENTS.md': 'nothing\n',
    '.husky/pre-commit': 'x',
  });
  const r = await fleetConformance().run({ cwd: bad.dir });
  assert.equal(r.status, 'error');
  for (const re of [/"schema" must be 1/, /missing required string name/, /docs\.missing points at nope\.md/, /does not mention the gate command/, /unknown convention "typo"/, /no gate\.fix_command/]) assert.match(r.output, re);
});

test('license_check and secret_scan preconditions', async () => {
  const { dir } = gitRepo({ 'a': 'x' });
  assert.equal((await licenseCheck().run({ cwd: dir })).status, 'skip');
  assert.equal((await licenseCheck({ public: true }).run({ cwd: dir })).status, 'error');
  const r = await secretScan().run({ cwd: dir, env: env() });
  assert.equal(r.status, 'error');
  assert.match(r.output, /gitleaks is not installed|no \.gitleaks\.toml/);
  const plain = tempDir();
  assert.equal((await secretScan().run({ cwd: plain, env: env() })).status, 'error');
});

test('secret_scan finds a planted key and passes a clean tree', async (t) => {
  const { run } = await import('../src/quality/shell.js');
  if ((await run(['gitleaks', 'version'])).code === 127) return t.skip('gitleaks not installed');
  const clean = gitRepo({ '.gitleaks.toml': '[extend]\nuseDefault = true\n', 'a.md': 'hello\n' });
  const ok = await secretScan().run({ cwd: clean.dir, env: env() });
  assert.equal(ok.status, 'ok', ok.output);
  // Built at runtime so no token-shaped literal is ever committed.
  const { randomBytes } = await import('node:crypto');
  const token = 'ghp_' + randomBytes(27).toString('base64').replace(/[^A-Za-z0-9]/g, 'x').slice(0, 36);
  const leaky = gitRepo({ '.gitleaks.toml': '[extend]\nuseDefault = true\n', 'k.env': `GITHUB_TOKEN=${token}\n` });
  const bad = await secretScan().run({ cwd: leaky.dir, env: env() });
  assert.equal(bad.status, 'error', bad.output);
  assert.ok(!bad.output.includes(token), 'secret must be redacted');
});
