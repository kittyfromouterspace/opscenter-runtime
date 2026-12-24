// Step constructors. A step is {name, audit?, run(ctx) -> {status, output},
// fix?(ctx)}; status is 'ok' | 'warning' | 'error' | 'skip'. ctx = {cwd, env}.
import { cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { run, trackedFiles } from './shell.js';
import { isKnown, load as loadAllowlist } from './allowlist.js';

const ok = (output) => ({ status: 'ok', output });
const error = (output) => ({ status: 'error', output });
const skip = (output) => ({ status: 'skip', output });

/**
 * A step that runs one command (argv, no shell). Exit 0 is ok; anything else
 * is an error, or a warning with `warnOnly`. `fix` is the argv fix mode runs.
 * `when(ctx)` may return a string: the step is skipped with that reason.
 */
export function command(name, argv, { fix, warnOnly = false, env = {}, audit, when } = {}) {
  const runArgv = async (args, ctx) => run(args, { cwd: ctx.cwd, env: { ...ctx.env, ...env } });
  return {
    name,
    audit,
    async run(ctx) {
      const reason = when?.(ctx);
      if (typeof reason === 'string') return skip(`SKIP: ${reason}`);
      const { code, output } = await runArgv(argv, ctx);
      if (code === 0) return ok(output);
      const head = code === 127 ? `FAIL: ${argv[0]} could not run (exit 127)\n` : `FAIL: ${argv.join(' ')} exited ${code}\n`;
      return { status: warnOnly ? 'warning' : 'error', output: head + output };
    },
    fix: fix ? async (ctx) => runArgv(fix, ctx) : undefined,
  };
}

/** A command step that only runs when a file exists in the repo. */
export function commandIf(path, name, argv, opts = {}) {
  return command(name, argv, { ...opts, when: (ctx) => (existsSync(join(ctx.cwd, path)) ? null : `no ${path}`) });
}

// --- secret_scan: gitleaks over the tracked tree as it is on disk ----------
//
// The tree scan (`gitleaks dir` over a copy of the tracked files) is the
// default, the same as the Elixir step; it can't be fooled by a worktree
// whose git dir is elsewhere. `history: true` also scans every commit
// (`gitleaks git`), so a key that was committed and later deleted still
// fails; a history scan that reports 0 commits is a failure, never a pass.
// .gitleaksignore applies to both (fingerprints: path:rule:line for the
// tree, commit:path:rule:line for history).

export function secretScan({ history = false } = {}) {
  return {
    name: 'secret_scan',
    async run({ cwd, env }) {
      const config = join(cwd, '.gitleaks.toml');
      const version = await run(['gitleaks', 'version'], { cwd, env });
      if (version.code === 127) return error('FAIL: gitleaks is not installed — see https://github.com/gitleaks/gitleaks#installing');
      if (!existsSync(config)) return error('FAIL: no .gitleaks.toml — a scan with bare defaults reads like a clean one. Add the config.');
      const files = await trackedFiles(cwd);
      if (!files || files.length === 0) return error('FAIL: git ls-files listed nothing — not a git checkout?');
      const ignore = join(cwd, '.gitleaksignore');
      const common = ['--config', config, ...(existsSync(ignore) ? ['--gitleaks-ignore-path', ignore] : []), '--redact', '--verbose', '--no-banner', '--no-color'];
      const scratch = mkdtempSync(join(tmpdir(), 'secret-scan-'));
      let tree;
      try {
        for (const rel of files) {
          const src = join(cwd, rel);
          if (!existsSync(src) || !statSync(src).isFile()) continue;
          mkdirSync(dirname(join(scratch, rel)), { recursive: true });
          cpSync(src, join(scratch, rel));
        }
        tree = await run(['gitleaks', 'dir', '.', ...common], { cwd: scratch, env });
      } finally {
        rmSync(scratch, { recursive: true, force: true });
      }
      if (!history) return tree.code === 0 ? ok(tree.output || 'OK: no leaks found') : error(tree.output);
      const hist = await run(['gitleaks', 'git', '.', ...common], { cwd, env });
      const out = `== tree ==\n${tree.output}\n== history ==\n${hist.output}`;
      if (tree.code !== 0 || hist.code !== 0) return error(out);
      if (/\b0 commits scanned/.test(hist.output)) return error(`FAIL: the history scan saw 0 commits (a worktree whose git dir isn't reachable?)\n${out}`);
      return ok(out);
    },
  };
}

// --- license_check: public repos must ship a LICENSE -----------------------

export function licenseCheck({ public: isPublic = false } = {}) {
  return {
    name: 'license_check',
    async run({ cwd }) {
      if (!isPublic) return skip('SKIP: private repo');
      return ['LICENSE', 'LICENSE.md', 'LICENSE.txt'].some((f) => existsSync(join(cwd, f)))
        ? ok('OK: LICENSE present')
        : error('FAIL: public repo without a LICENSE file');
    },
  };
}

// --- no_debug_output: debugging calls in production code, with the ratchet --

// Whole-line comments (//, #, /* and docblock * lines) are commented-out code
// or prose, not output. A trailing comment after code still counts.
const COMMENT_LINE = /^\s*(\/\/|#|\/\*|\*)/;

export function noDebugOutput({ pattern, roots, exts, name = 'no_debug_output' }) {
  return {
    name,
    async run({ cwd }) {
      const files = (await trackedFiles(cwd)) ?? [];
      const known = loadAllowlist(cwd);
      const fresh = [];
      let scanned = 0;
      for (const rel of files) {
        if (!roots.some((r) => rel === r || rel.startsWith(r.replace(/\/?$/, '/')))) continue;
        if (exts && !exts.some((e) => rel.endsWith(e))) continue;
        let text;
        try {
          text = readFileSync(join(cwd, rel), 'utf8');
        } catch {
          continue;
        }
        scanned++;
        text.split(/\r?\n/).forEach((line, i) => {
          if (COMMENT_LINE.test(line)) return;
          if (pattern.test(line) && !isKnown(known, name, rel, i + 1)) fresh.push(`${rel}:${i + 1}: ${line.trim().slice(0, 120)}`);
        });
      }
      if (fresh.length === 0) return ok(`OK: ${scanned} files scanned, no new debug output`);
      return error(
        `FAIL: new debug output (remove it, or allowlist known debt in config/quality_allowlist.txt as ${name}:<path>):\n` + fresh.join('\n')
      );
    },
  };
}

// --- fleet_conformance: the repo manifest, opt-in ---------------------------

const MANIFEST = '.opscenter/repo.json';
const CONVENTIONS = ['no_git_hooks', 'no_file_backlog'];

export function fleetConformance() {
  return {
    name: 'fleet_conformance',
    async run({ cwd }) {
      const path = join(cwd, MANIFEST);
      if (!existsSync(path)) return skip(`SKIP: no ${MANIFEST} — repo conformance not adopted`);
      let m;
      try {
        m = JSON.parse(readFileSync(path, 'utf8'));
      } catch (e) {
        return error(`FAIL: ${MANIFEST} is not valid JSON: ${e.message}`);
      }
      if (!m || typeof m !== 'object' || Array.isArray(m)) return error(`FAIL: ${MANIFEST} must be a JSON object`);
      const errors = [];
      const warnings = [];
      if (m.schema !== 1) errors.push(`"schema" must be 1, got ${JSON.stringify(m.schema)}`);
      for (const key of [['name'], ['gate', 'command'], ['docs', 'agents']]) {
        if (typeof key.reduce((o, k) => o?.[k], m) !== 'string') errors.push(`missing required string ${key.join('.')}`);
      }
      for (const [key, rel] of Object.entries(m.docs || {})) {
        if (typeof rel === 'string' && !existsSync(join(cwd, rel))) errors.push(`docs.${key} points at ${rel}, which does not exist`);
      }
      if (typeof m.gate?.fix_command !== 'string') warnings.push('no gate.fix_command — adopt fix mode');
      const agents = m.docs?.agents;
      if (typeof agents === 'string' && existsSync(join(cwd, agents)) && typeof m.gate?.command === 'string') {
        if (!readFileSync(join(cwd, agents), 'utf8').includes(m.gate.command)) errors.push(`${agents} does not mention the gate command \`${m.gate.command}\``);
      }
      const conventions = m.conventions ?? [];
      if (!Array.isArray(conventions)) errors.push('"conventions" must be a list');
      else {
        for (const c of conventions) if (!CONVENTIONS.includes(c)) errors.push(`unknown convention ${JSON.stringify(c)} (known: ${CONVENTIONS.join(', ')})`);
        const files = (await trackedFiles(cwd)) ?? [];
        if (conventions.includes('no_git_hooks')) {
          if (files.some((f) => f.startsWith('.husky/'))) errors.push('no_git_hooks: .husky/ is tracked — move hook logic into gate steps');
          const hooksPath = await run(['git', 'config', '--get', 'core.hooksPath'], { cwd });
          if (hooksPath.code === 0 && hooksPath.output.trim() !== '') errors.push('no_git_hooks: core.hooksPath is set');
        }
        if (conventions.includes('no_file_backlog') && files.some((f) => f.startsWith('docs/backlog/'))) {
          errors.push('no_file_backlog: docs/backlog/ is tracked — the backlog lives in OpsCenter');
        }
      }
      const lines = [...errors.map((e) => `${MANIFEST}: ${e}`), ...warnings.map((w) => `${MANIFEST}: warning: ${w}`)];
      if (errors.length) return error('FAIL:\n' + lines.join('\n'));
      if (warnings.length) return { status: 'warning', output: lines.join('\n') };
      return ok(`OK: ${MANIFEST} valid; conventions conform`);
    },
  };
}

/** Several commands run in order as one step; the first failure ends it. */
export function sequence(name, argvs, { when, audit } = {}) {
  return {
    name,
    audit,
    async run(ctx) {
      const reason = when?.(ctx);
      if (typeof reason === 'string') return skip(`SKIP: ${reason}`);
      let log = '';
      for (const argv of argvs) {
        const { code, output } = await run(argv, { cwd: ctx.cwd, env: ctx.env });
        log += `$ ${argv.join(' ')}\n${output}\n`;
        if (code !== 0) return error(`FAIL: ${argv.join(' ')} exited ${code}\n${log}`);
      }
      return ok(log);
    },
  };
}

/**
 * "1234 tests, 1 failures (2 errors, 5 skipped)": the harness reads test
 * counts with ExUnit's summary pattern (OpsCenterAgent.ExUnitSummary), so the
 * test step's summary is always this line. Failures include errors. Uses the
 * first suite's totals; without them, counts the cases.
 */
export function junitSummary(xml) {
  const suite = /<testsuite\b([^>]*)>/.exec(xml);
  const attr = (name) => {
    const m = suite && new RegExp(`\\b${name}="(\\d+)"`).exec(suite[1]);
    return m ? Number(m[1]) : null;
  };
  let tests = attr('tests');
  let failures = attr('failures');
  let errors = attr('errors') ?? 0;
  const skipped = attr('skipped') ?? 0;
  const warnings = attr('warnings') ?? 0;
  if (tests === null) {
    const cases = [...xml.matchAll(/<testcase\b[^>]*?(\/>|>([\s\S]*?)<\/testcase>)/g)];
    tests = cases.length;
    failures = cases.filter((c) => c[2] && /<(failure|error)\b/.test(c[2])).length;
    errors = 0;
  }
  const extra = [errors && `${errors} errors`, skipped && `${skipped} skipped`, warnings && `${warnings} warnings`].filter(Boolean);
  return `${tests} tests, ${(failures ?? 0) + errors} failures${extra.length ? ` (${extra.join(', ')})` : ''}`;
}

const valueOf = (v, ctx) => (typeof v === 'function' ? v(ctx) : v);

/**
 * Run a test command that writes JUnit XML, and apply the allowlist ratchet to
 * failing test FILES: `test:<path>` entries are known red files, anything else
 * red fails the gate. A suite that produced no report is an error, never a pass.
 *
 * `argv`, `reportPath` and `env` may be functions of ctx (ctx.logDir keeps the
 * JUnit file out of the checkout). `prepare(ctx)` runs first and may return
 * {made: [paths relative to cwd], log}: those files are removed after the run,
 * pass or fail. The result's `summary` is the ExUnit-style count line.
 */
export function junitTests({ name = 'test', argv, reportPath, fileAttr = 'file', env = {}, prepare } = {}) {
  const testEnv = () => valueOf(env, {});
  const argvFor = (ctx) => valueOf(argv, ctx);
  return {
    name,
    audit: 'strict',
    testEnv,
    argvFor,
    prepare,
    async run(ctx) {
      const report = resolve(ctx.cwd, valueOf(reportPath, ctx));
      const args = argvFor(ctx);
      const runEnv = { ...ctx.env, ...testEnv() };
      rmSync(report, { force: true });
      let made = [];
      let preLog = '';
      try {
        if (prepare) {
          const p = (await prepare({ ...ctx, env: runEnv })) || {};
          made = p.made || [];
          preLog = p.log ? `${p.log}\n` : '';
          if (p.error) return error(`FAIL: test preparation failed\n${preLog}`);
        }
        const { code, output } = await run(args, { cwd: ctx.cwd, env: runEnv });
        const out = preLog + output;
        if (!existsSync(report)) return error(`FAIL: ${args.join(' ')} exited ${code} and wrote no ${report}\n${out}`);
        const xml = readFileSync(report, 'utf8');
        const failed = new Set();
        for (const m of xml.matchAll(/<testcase\b([^>]*?)(\/>|>([\s\S]*?)<\/testcase>)/g)) {
          if (!m[3] || !/<(failure|error)\b/.test(m[3])) continue;
          const attr = new RegExp(`\\b${fileAttr}="([^"]+)"`).exec(m[1]);
          // Pest writes file="path::test name"; the ratchet works on files.
          const file = attr ? attr[1].split('::')[0].replace(ctx.cwd.replace(/\/?$/, '/'), '') : '(unknown file)';
          failed.add(file);
        }
        const total = (xml.match(/<testcase\b/g) || []).length;
        if (total === 0) return error(`FAIL: ${report} lists no test cases\n${out}`);
        const summary = junitSummary(xml);
        const known = loadAllowlist(ctx.cwd);
        const fresh = [...failed].filter((f) => !isKnown(known, name, f));
        const knownRed = failed.size - fresh.length;
        if (fresh.length) {
          return { status: 'error', summary, output: `${summary}\nFAIL: ${fresh.length} test file(s) newly red (of ${failed.size} red, ${total} cases):\n${fresh.join('\n')}\n\n${out.split('\n').slice(-60).join('\n')}` };
        }
        if (code !== 0 && failed.size === 0) return { status: 'error', summary, output: `${summary}\nFAIL: ${args.join(' ')} exited ${code} with no failing case in the report\n${out}` };
        return { status: 'ok', summary, output: `${summary}\nOK: ${total} cases; ${knownRed ? `${knownRed} known-red file(s) allowlisted` : 'all green'}\n${out}` };
      } finally {
        for (const rel of made) rmSync(join(ctx.cwd, rel), { force: true });
      }
    },
  };
}

// --- shell_syntax: sh -n / bash -n on the repo's scripts, by shebang ---------

export function shellSyntax({ globs = ['bin/*', 'scripts/*.sh'] } = {}) {
  const matchers = globs.map((g) => new RegExp('^' + g.split('*').map((p) => p.replace(/[.+?^${}()|[\]\\]/g, '\\$&')).join('[^/]*') + '$'));
  return {
    name: 'shell_syntax',
    async run({ cwd, env }) {
      // The files on disk, tracked or not: a new script is checked before its first commit.
      const dirs = [...new Set(globs.map((g) => dirname(g)))];
      const files = dirs
        .flatMap((d) => {
          try {
            return readdirSync(join(cwd, d)).map((f) => `${d}/${f}`);
          } catch {
            return [];
          }
        })
        .filter((f) => matchers.some((m) => m.test(f)) && statSync(join(cwd, f)).isFile())
        .sort();
      const lines = [];
      let bad = 0;
      let n = 0;
      for (const rel of files) {
        let first;
        try {
          first = readFileSync(join(cwd, rel), 'utf8').split('\n', 1)[0];
        } catch {
          continue;
        }
        const shell = /^#!.*\bbash\b/.test(first) ? 'bash' : /^#!.*\bsh\b/.test(first) ? 'sh' : null;
        if (!shell) continue;
        n++;
        const r = await run([shell, '-n', rel], { cwd, env });
        if (r.code === 0) lines.push(`ok  ${shell} -n ${rel}`);
        else {
          bad++;
          lines.push(`BAD ${shell} -n ${rel}\n${r.output.trim()}`);
        }
      }
      lines.push(`${n} shell scripts checked`);
      return bad ? error(`FAIL: ${bad} script(s) don't parse\n${lines.join('\n')}`) : ok(lines.join('\n'));
    },
  };
}

// --- deps_audit for PHP: composer audit against a baseline -------------------

/**
 * `composer audit` with a baseline file (one advisory id per line, `#`
 * comments): no advisories is ok, only known ones a warning, anything new an
 * error. With `npm: true` and a package-lock.json, `npm audit --omit=dev
 * --audit-level=high` joins in (production dependencies only).
 */
export function composerAudit({ baseline = 'config/quality_audit_baseline.txt', noDev = false, npm = false, cmd = run } = {}) {
  return {
    name: 'deps_audit',
    async run({ cwd, env }) {
      const argv = ['composer', 'audit', '--locked', '--format=json', '--no-interaction', ...(noDev ? ['--no-dev'] : [])];
      const r = await cmd(argv, { cwd, env });
      let json;
      try {
        json = JSON.parse(r.output.slice(r.output.indexOf('{')));
      } catch {
        return error(`FAIL: composer audit gave no JSON (exit ${r.code})\n${r.output}`);
      }
      const file = join(cwd, baseline);
      const known = new Set(
        existsSync(file)
          ? readFileSync(file, 'utf8')
              .split(/\r?\n/)
              .map((l) => l.replace(/#.*/, '').trim())
              .filter(Boolean)
          : []
      );
      const fresh = [];
      let old = 0;
      for (const [pkg, list] of Object.entries(json.advisories || {})) {
        for (const a of Array.isArray(list) ? list : Object.values(list)) {
          const id = a.advisoryId || '?';
          if (known.has(id)) old++;
          else fresh.push(`${pkg} ${a.severity || 'unknown'} ${id} ${a.title || ''}`.trim());
        }
      }
      let summary = `composer: ${fresh.length} new advisories, ${old} known (in ${baseline})`;
      const lines = [summary, ...fresh.map((l) => `  NEW ${l}`)];
      let status = fresh.length ? 'error' : old ? 'warning' : 'ok';
      if (npm && existsSync(join(cwd, 'package-lock.json'))) {
        const n = await cmd(['npm', 'audit', '--omit=dev', '--audit-level=high', '--json'], { cwd, env });
        if (n.code === 0) lines.push('npm: no high or critical advisories in production dependencies');
        else if (n.code === 127) {
          lines.push('npm: not installed, production audit not run');
          if (status === 'ok') status = 'warning';
        } else {
          lines.push('npm: high/critical advisories in production dependencies');
          status = 'error';
        }
        summary = lines.filter((l) => !l.startsWith('  NEW')).join('\n');
      }
      return { status, summary, output: lines.join('\n') };
    },
  };
}
