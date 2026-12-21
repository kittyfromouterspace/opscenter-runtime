// Quality gate preset for Laravel (PHP) apps. Mirrors the Elixir Best set:
// compile (php -l + composer validate, blocking) → dev checks (format via
// Pint, lockfile, debug output, secrets, confidentiality, conformance,
// licence) → test (Pest/PHPUnit JUnit, file-level ratchet) → security
// (composer audit, PHPStan when the repo has it).
import { existsSync } from 'node:fs';
import { join } from 'node:path';
import { command, commandIf, sequence, fleetConformance, junitTests, licenseCheck, noDebugOutput, secretScan } from '../steps.js';
import { confidentiality } from '../confidentiality.js';
import { run, trackedFiles } from '../shell.js';

const PHP_ROOTS = ['app', 'bootstrap', 'config', 'database', 'routes', 'src'];

/** php -l on every tracked PHP file under the roots (batched, in parallel). */
export function phpLint({ php = 'php', roots = PHP_ROOTS, batch = 50 } = {}) {
  return {
    name: 'compile',
    audit: 'strict',
    async run({ cwd, env }) {
      const files = ((await trackedFiles(cwd)) ?? []).filter((f) => f.endsWith('.php') && roots.some((r) => f.startsWith(`${r}/`)) && existsSync(join(cwd, f)));
      if (files.length === 0) return { status: 'error', output: `FAIL: no tracked PHP files under ${roots.join(', ')}` };
      const validate = await run(['composer', 'validate', '--no-check-publish', '--no-interaction'], { cwd, env });
      const errors = [];
      if (validate.code !== 0) errors.push(`composer validate exited ${validate.code}:\n${validate.output}`);
      const chunks = [];
      for (let i = 0; i < files.length; i += batch) chunks.push(files.slice(i, i + batch));
      // php -l accepts one file per invocation on older PHPs; run files individually, chunks concurrently.
      await Promise.all(
        chunks.map(async (chunk) => {
          for (const f of chunk) {
            const r = await run([php, '-l', '-d', 'display_errors=1', f], { cwd, env });
            if (r.code !== 0) errors.push(`${f}: ${r.output.trim()}`);
          }
        })
      );
      if (errors.length) return { status: 'error', output: `FAIL: ${errors.length} problem(s):\n${errors.join('\n')}` };
      return { status: 'ok', output: `OK: ${files.length} PHP files lint clean; composer.json valid\n${validate.output.trim()}` };
    },
  };
}

/**
 * @param {object} o
 * @param {string} o.repo            repo name for the report
 * @param {boolean} [o.public]       public repo: licence required, denylist on
 * @param {string[]} [o.testArgv]    test command; must write JUnit to o.junit
 * @param {string} [o.junit]         JUnit path relative to the repo
 * @param {string[]} [o.debugRoots]  roots for no_debug_output
 * @param {object} [o.testEnv]       extra environment for the test command
 * @param {string[][]} [o.assets]    asset build (e.g. npm ci + npm run build), run
 *                                   in the blocking compile phase: page tests need
 *                                   the Vite manifest
 */
export function laravel({
  repo,
  public: isPublic = false,
  junit = 'storage/quality/junit.xml',
  testArgv = ['vendor/bin/pest', '--log-junit', 'storage/quality/junit.xml'],
  debugRoots = ['app', 'routes', 'config', 'database'],
  testEnv = {},
  assets = null,
} = {}) {
  return {
    repo,
    toolchain: async () => {
      const r = await run(['php', '-r', 'echo PHP_VERSION;']);
      return r.code === 0 ? { php: r.output.trim() } : {};
    },
    phases: [
      { name: 'compile', blocking: true, steps: [phpLint(), ...(assets ? [sequence('assets', assets)] : [])] },
      {
        name: 'dev_checks',
        steps: [
          command('format', ['vendor/bin/pint', '--test'], { warnOnly: true, fix: ['vendor/bin/pint'] }),
          command('lockfile', ['composer', 'install', '--dry-run', '--no-interaction', '--no-scripts', '--no-plugins']),
          noDebugOutput({ pattern: /(?<![\w>:$])(dd|dump|var_dump|ray|print_r)\s*\(|->(dd|dump)\(\)/, roots: debugRoots, exts: ['.php'] }),
          secretScan(),
          confidentiality({ denylist: isPublic }),
          fleetConformance(),
          licenseCheck({ public: isPublic }),
        ],
      },
      { name: 'test', steps: [junitTests({ argv: testArgv, reportPath: junit, env: testEnv })] },
      {
        name: 'security',
        steps: [
          command('deps_audit', ['composer', 'audit', '--locked', '--no-dev', '--abandoned=report', '--no-interaction']),
          commandIf('phpstan.neon', 'static_analysis', ['vendor/bin/phpstan', 'analyse', '--no-progress', '--memory-limit=1G']),
        ],
      },
    ],
  };
}

export default laravel;
