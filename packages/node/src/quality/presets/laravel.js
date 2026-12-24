// Quality gate preset for Laravel (PHP) apps. Mirrors the Elixir Best set:
// deps + compile (composer install; php -l + composer validate; blocking) →
// dev checks (Pint, lockfile, shell scripts, debug output, secrets,
// confidentiality, conformance, licence) → test (Pest/PHPUnit JUnit,
// file-level ratchet, ExUnit-style count) → security (composer audit against
// a baseline, PHPStan when the repo has it).
import { randomBytes } from 'node:crypto';
import { existsSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { availableParallelism } from 'node:os';
import { commandIf, sequence, fleetConformance, junitTests, licenseCheck, noDebugOutput, secretScan, shellSyntax, composerAudit, command } from '../steps.js';
import { confidentiality } from '../confidentiality.js';
import { run, trackedFiles } from '../shell.js';

const PHP_ROOTS = ['app', 'bootstrap', 'config', 'database', 'routes', 'src'];
const ok = (output) => ({ status: 'ok', output });
const error = (output) => ({ status: 'error', output });

/**
 * php -l on every tracked PHP file under the roots, and composer validate
 * (`--strict` by default: warnings fail too, like --warnings-as-errors).
 */
export function phpLint({ php = 'php', roots = PHP_ROOTS, batch = 50, strict = true } = {}) {
  return {
    name: 'compile',
    audit: 'strict',
    async run({ cwd, env }) {
      const files = ((await trackedFiles(cwd)) ?? []).filter((f) => f.endsWith('.php') && roots.some((r) => f.startsWith(`${r}/`)) && existsSync(join(cwd, f)));
      if (files.length === 0) return error(`FAIL: no tracked PHP files under ${roots.join(', ')}`);
      const validate = await run(['composer', 'validate', ...(strict ? ['--strict'] : []), '--no-check-publish', '--no-interaction'], { cwd, env });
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
      if (errors.length) return error(`FAIL: ${errors.length} problem(s):\n${errors.join('\n')}`);
      return ok(`OK: ${files.length} PHP files lint clean; composer.json valid\n${validate.output.trim()}`);
    },
  };
}

/** composer install, unless vendor/ is already newer than composer.lock. */
export function composerDeps() {
  return {
    name: 'deps',
    async run({ cwd, env }) {
      const autoload = join(cwd, 'vendor/autoload.php');
      const lock = join(cwd, 'composer.lock');
      if (existsSync(autoload) && existsSync(lock) && statSync(autoload).mtimeMs > statSync(lock).mtimeMs) return ok('vendor/ is up to date with composer.lock');
      const r = await run(['composer', 'install', '--no-interaction', '--no-progress', '--no-scripts'], { cwd, env });
      if (r.code === 0) return ok(r.output);
      return error(`${r.code === 127 ? 'FAIL: composer could not run (exit 127)' : `FAIL: composer install exited ${r.code}`}\n${r.output}`);
    },
  };
}

/**
 * Pint. `--test` in the gate is an error by default, as `mix format
 * --check-formatted` is; `warnOnly` for a repo still paying off format debt.
 * QUALITY_FORMAT_BASE=<ref> checks only files changed since <ref>.
 */
export function pintFormat({ warnOnly = false } = {}) {
  const bin = 'vendor/bin/pint';
  return {
    name: 'format',
    async run({ cwd, env }) {
      if (!existsSync(join(cwd, bin))) return error(`FAIL: ${bin} is missing — the deps step failed or didn't run, or Pint isn't a dev dependency`);
      const base = env?.QUALITY_FORMAT_BASE;
      const argv = [bin, '--test', ...(base ? [`--diff=${base}`] : [])];
      const r = await run(argv, { cwd, env });
      const head = base ? `checking files changed since ${base} only (QUALITY_FORMAT_BASE)\n` : '';
      if (r.code === 0) return ok(head + r.output);
      return { status: warnOnly ? 'warning' : 'error', output: `${head}FAIL: ${argv.join(' ')} exited ${r.code} — run the fix command\n${r.output}` };
    },
    fix: async ({ cwd, env }) => run([bin], { cwd, env }),
  };
}

/**
 * Environment that makes the suite independent of the developer's .env: a
 * throwaway APP_KEY (fresh each run, never a real one), sqlite in memory,
 * array cache/session/mail, sync queue. `extra` (the app's own keys) wins.
 */
export function laravelTestEnv(extra = {}) {
  return {
    APP_ENV: 'testing',
    APP_DEBUG: 'false',
    APP_URL: 'http://localhost',
    APP_KEY: `base64:${randomBytes(32).toString('base64')}`,
    DB_CONNECTION: 'sqlite',
    DB_DATABASE: ':memory:',
    CACHE_DRIVER: 'array',
    CACHE_STORE: 'array',
    SESSION_DRIVER: 'array',
    QUEUE_CONNECTION: 'sync',
    MAIL_MAILER: 'array',
    BROADCAST_CONNECTION: 'log',
    BROADCAST_DRIVER: 'log',
    FILESYSTEM_DISK: 'local',
    ...extra,
  };
}

export const ENV_MARK = '# written by opscenter-quality (test step); safe to delete';

// Boots the app the way a test does: it must have loaded the scratch env file,
// and each expected config key must hold its default.
const SELF_CHECK = `
require "vendor/autoload.php";
$app = require "bootstrap/app.php";
$app->make(Illuminate\\Contracts\\Console\\Kernel::class)->bootstrap();
$want = realpath(getenv("QG_SCRATCH_ENV"));
$got = realpath($app->environmentFilePath()) ?: $app->environmentFilePath();
$bad = [];
if ($got !== $want) $bad[] = "loaded $got, not the scratch env file";
foreach (json_decode(getenv("QG_EXPECT") ?: "{}", true) as $k => $v) {
    if (config($k) !== $v) $bad[] = "$k is " . var_export(config($k), true) . ", expected " . var_export($v, true);
}
echo $bad ? implode("; ", $bad) : "ok";
exit($bad ? 1 : 0);
`;

/**
 * Before the suite:
 * - keep the checkout's .env out of it. With APP_ENV set in the real
 *   environment, Laravel loads .env.<APP_ENV> instead of .env when it exists,
 *   so an empty, marked one is written for the run: every value is then the
 *   gate's environment or a config/*.php default, as on a fresh checkout. A
 *   developer's own file of that name is refused and never touched; a marked
 *   leftover from a killed run is reused. A self-check boots the app and fails
 *   unless it loaded the scratch file (and `expectConfig` keys hold their
 *   defaults);
 * - clear a cached config (it would override the env);
 * - without a Vite manifest, write public/hot so @vite tags render without a
 *   frontend build;
 * - with Passport installed and no keys, generate a throwaway pair.
 * Whatever is created here is removed after the run, pass or fail.
 */
export function laravelTestPreparer({ expectConfig = {} } = {}) {
  return async function prepareLaravelTests({ cwd, env }) {
    const made = [];
    const log = [];
    const fail = (line) => ({ made, log: [...log, line].join('\n'), error: true });
    const appEnv = env?.APP_ENV;
    const isApp = existsSync(join(cwd, 'artisan'));
    if (isApp && appEnv) {
      const name = `.env.${appEnv}`;
      const file = join(cwd, name);
      if (existsSync(file) && readFileSync(file, 'utf8').split('\n', 1)[0] !== ENV_MARK) {
        return fail(`a local ${name} exists; Laravel would load it into the test run instead of the gate's environment.\nmove it aside and run the gate again (the gate never edits or moves it)`);
      }
      writeFileSync(file, `${ENV_MARK}\n`);
      made.push(name);
      log.push(`wrote an empty ${name}: the checkout's .env is not read during the run`);
    }
    if (isApp) {
      const c = await run(['php', 'artisan', 'config:clear', '--no-interaction'], { cwd, env });
      if (c.code !== 0) return fail(`php artisan config:clear exited ${c.code}\n${c.output}`);
    }
    if (isApp && appEnv && existsSync(join(cwd, 'bootstrap/app.php'))) {
      const chk = await run(['php', '-r', SELF_CHECK], { cwd, env: { ...env, QG_SCRATCH_ENV: join(cwd, `.env.${appEnv}`), QG_EXPECT: JSON.stringify(expectConfig) } });
      if (chk.code !== 0) return fail(`env self-check failed: ${chk.output.trim()}`);
      log.push('env self-check: ok (only the gate environment and config defaults)');
    }
    if (existsSync(join(cwd, 'public')) && !existsSync(join(cwd, 'public/build/manifest.json')) && !existsSync(join(cwd, 'public/hot'))) {
      writeFileSync(join(cwd, 'public/hot'), 'http://localhost:5173');
      made.push('public/hot');
      log.push('no frontend build: wrote public/hot for the test run');
    }
    if (existsSync(join(cwd, 'vendor/laravel/passport')) && !existsSync(join(cwd, 'storage/oauth-private.key')) && !existsSync(join(cwd, 'storage/oauth-public.key'))) {
      const k = await run(['php', 'artisan', 'passport:keys', '--no-interaction'], { cwd, env });
      if (k.code !== 0) return fail(`php artisan passport:keys exited ${k.code}\n${k.output}`);
      made.push('storage/oauth-private.key', 'storage/oauth-public.key');
      log.push('no Passport keys: generated a throwaway pair for the test run');
    }
    return { made, log: log.join('\n') };
  };
}

export const prepareLaravelTests = laravelTestPreparer();

/**
 * @param {object} o
 * @param {string} o.repo              repo name for the report
 * @param {boolean} [o.public]         public repo: licence required, denylist on
 * @param {string[]|Function} [o.testArgv]  test command (argv or ctx => argv); must write JUnit to o.junit
 * @param {string|Function} [o.junit]  JUnit path (relative to the repo, absolute, or ctx => path)
 * @param {boolean|'auto'} [o.parallel]  Pest --parallel (auto: when paratest is installed);
 *                                     QUALITY_TEST_SERIAL=1 turns it off, QUALITY_TEST_PROCESSES=N sizes it
 * @param {object} [o.testEnv]         extra environment for the test command
 * @param {boolean} [o.isolatedTestEnv]  false: don't impose laravelTestEnv (the suite needs a real DB)
 * @param {object} [o.expectConfig]   config keys the env self-check asserts hold these values
 * @param {string[]} [o.debugRoots]    roots for no_debug_output
 * @param {string} [o.auditBaseline]   known composer advisories (warning, not error)
 * @param {boolean} [o.formatWarnOnly] Pint findings are a warning
 * @param {boolean} [o.secretHistory]  secret_scan also scans git history
 * @param {string[][]} [o.assets]      asset build (npm ci + npm run build), in the blocking
 *                                     compile phase; `assetsOptIn` names an env var that must be
 *                                     "1" for it to run (otherwise it is a skip)
 * @param {string} [o.assetsOptIn]
 */
export function laravel({
  repo,
  public: isPublic = false,
  junit = (ctx) => join(ctx.logDir, 'test-junit.xml'),
  testArgv = null,
  parallel = 'auto',
  debugRoots = ['app', 'routes', 'config', 'database'],
  testEnv = {},
  isolatedTestEnv = true,
  expectConfig = {},
  auditBaseline = 'config/quality_audit_baseline.txt',
  formatWarnOnly = false,
  secretHistory = false,
  assets = null,
  assetsOptIn = null,
} = {}) {
  const junitPath = (ctx) => (typeof junit === 'function' ? junit(ctx) : junit);
  const pestArgv = (ctx) => {
    const usePar = ctx.env?.QUALITY_TEST_SERIAL !== '1' && (parallel === true || (parallel === 'auto' && existsSync(join(ctx.cwd, 'vendor/brianium/paratest'))));
    const procs = ctx.env?.QUALITY_TEST_PROCESSES || String(availableParallelism());
    return ['php', 'vendor/bin/pest', ...(usePar ? ['--parallel', `--processes=${procs}`] : []), '--colors=never', '--log-junit', junitPath(ctx)];
  };
  const assetStep = assets
    ? sequence('frontend_build', assets, { when: assetsOptIn ? (ctx) => (ctx.env?.[assetsOptIn] === '1' ? null : `opt-in with ${assetsOptIn}=1`) : undefined })
    : null;
  return {
    repo,
    toolchain: async () => {
      const r = await run(['php', '-r', 'echo PHP_VERSION;']);
      const c = await run(['composer', '--version']);
      return { ...(r.code === 0 ? { php: r.output.trim() } : {}), ...(c.code === 0 ? { composer: (/(\d+\.\d+\.\d+)/.exec(c.output) || [])[1] } : {}) };
    },
    profiles: {
      precommit: ['format', 'shell_syntax', 'no_debug_output'],
      prepush: ['deps', 'compile', 'format', 'shell_syntax', 'test', 'no_debug_output'],
    },
    phases: [
      { name: 'compile', blocking: true, steps: [composerDeps(), phpLint(), ...(assetStep ? [assetStep] : [])] },
      {
        name: 'dev_checks',
        steps: [
          pintFormat({ warnOnly: formatWarnOnly }),
          command('lockfile', ['composer', 'install', '--dry-run', '--no-interaction', '--no-scripts', '--no-plugins']),
          shellSyntax(),
          noDebugOutput({ pattern: /(?<![\w>:$])(dd|dump|var_dump|ray|print_r)\s*\(|->(dd|dump)\(\)/, roots: debugRoots, exts: ['.php'] }),
          secretScan({ history: secretHistory }),
          confidentiality({ denylist: isPublic }),
          fleetConformance(),
          licenseCheck({ public: isPublic }),
        ],
      },
      {
        name: 'test',
        steps: [
          junitTests({
            argv: testArgv || pestArgv,
            reportPath: junitPath,
            env: () => (isolatedTestEnv ? laravelTestEnv(testEnv) : { ...testEnv }),
            prepare: laravelTestPreparer({ expectConfig }),
          }),
        ],
      },
      {
        name: 'security',
        steps: [
          composerAudit({ baseline: auditBaseline, npm: true }),
          commandIf('phpstan.neon', 'static_analysis', ['vendor/bin/phpstan', 'analyse', '--no-progress', '--memory-limit=1G']),
        ],
      },
    ],
  };
}

export default laravel;
