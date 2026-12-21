// Step constructors. A step is {name, audit?, run(ctx) -> {status, output},
// fix?(ctx)}; status is 'ok' | 'warning' | 'error' | 'skip'. ctx = {cwd, env}.
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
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

export function secretScan() {
  return {
    name: 'secret_scan',
    async run({ cwd, env }) {
      const config = join(cwd, '.gitleaks.toml');
      const version = await run(['gitleaks', 'version'], { cwd, env });
      if (version.code === 127) return error('FAIL: gitleaks is not installed — see https://github.com/gitleaks/gitleaks#installing');
      if (!existsSync(config)) return error('FAIL: no .gitleaks.toml — a scan with bare defaults reads like a clean one. Add the config.');
      const files = await trackedFiles(cwd);
      if (!files || files.length === 0) return error('FAIL: git ls-files listed nothing — not a git checkout?');
      const scratch = mkdtempSync(join(tmpdir(), 'secret-scan-'));
      try {
        for (const rel of files) {
          const src = join(cwd, rel);
          if (!existsSync(src) || !statSync(src).isFile()) continue;
          mkdirSync(dirname(join(scratch, rel)), { recursive: true });
          cpSync(src, join(scratch, rel));
        }
        const ignore = join(cwd, '.gitleaksignore');
        const args = ['gitleaks', 'dir', '.', '--config', config];
        if (existsSync(ignore)) args.push('--gitleaks-ignore-path', ignore);
        args.push('--redact', '--verbose', '--no-banner', '--no-color');
        const { code, output } = await run(args, { cwd: scratch, env });
        return code === 0 ? ok(output || 'OK: no leaks found') : error(output);
      } finally {
        rmSync(scratch, { recursive: true, force: true });
      }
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
 * Run a test command that writes JUnit XML, and apply the allowlist ratchet to
 * failing test FILES: `test:<path>` entries are known red files, anything else
 * red fails the gate. A suite that produced no report is an error, never a pass.
 */
export function junitTests({ name = 'test', argv, reportPath, fileAttr = 'file', env = {} }) {
  return {
    name,
    audit: 'strict',
    async run(ctx) {
      const report = join(ctx.cwd, reportPath);
      rmSync(report, { force: true });
      const { code, output } = await run(argv, { cwd: ctx.cwd, env: { ...ctx.env, ...env } });
      if (!existsSync(report)) return error(`FAIL: ${argv.join(' ')} exited ${code} and wrote no ${reportPath}\n${output}`);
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
      if (total === 0) return error(`FAIL: ${reportPath} lists no test cases\n${output}`);
      const known = loadAllowlist(ctx.cwd);
      const fresh = [...failed].filter((f) => !isKnown(known, name, f));
      const knownRed = failed.size - fresh.length;
      if (fresh.length) return error(`FAIL: ${fresh.length} test file(s) newly red (of ${failed.size} red, ${total} cases):\n${fresh.join('\n')}\n\n${output.split('\n').slice(-60).join('\n')}`);
      if (code !== 0 && failed.size === 0) return error(`FAIL: ${argv.join(' ')} exited ${code} with no failing case in the report\n${output}`);
      return ok(`OK: ${total} cases; ${knownRed ? `${knownRed} known-red file(s) allowlisted` : 'all green'}`);
    },
  };
}
