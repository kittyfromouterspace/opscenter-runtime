// Quality gate preset for Next.js / TypeScript apps: compile (optional
// codegen + typecheck, blocking) → dev checks (lint, format when the repo has
// Prettier, installed-tree drift, debug output, secrets, confidentiality,
// conformance, licence, unused deps via knip when installed) → test →
// security (npm audit on production deps).
import { command, commandIf, fleetConformance, licenseCheck, noDebugOutput, secretScan, sequence } from '../steps.js';
import { confidentiality } from '../confidentiality.js';
import { existsSync } from 'node:fs';
import { join } from 'node:path';

const hasPrettier = (cwd) => ['.prettierrc', '.prettierrc.json', '.prettierrc.js', '.prettierrc.cjs', '.prettierrc.mjs', 'prettier.config.js', 'prettier.config.mjs'].some((f) => existsSync(join(cwd, f)));

/**
 * @param {object} o
 * @param {string} o.repo
 * @param {boolean} [o.public]
 * @param {string[][]} [o.compile]   argvs run in order as the blocking compile step
 * @param {string[]} [o.lint]
 * @param {string[]} [o.test]
 * @param {string} [o.auditLevel]    npm audit level for production deps
 * @param {string[]} [o.debugRoots]
 */
export function nextjs({
  repo,
  public: isPublic = false,
  compile = [['npx', '--no-install', 'tsc', '--noEmit']],
  lint = ['npm', 'run', 'lint'],
  test = ['npm', 'test'],
  auditLevel = 'high',
  debugRoots = ['src', 'app', 'pages', 'lib'],
} = {}) {
  return {
    repo,
    phases: [
      { name: 'compile', blocking: true, steps: [sequence('compile', compile)] },
      {
        name: 'dev_checks',
        steps: [
          command('lint', lint),
          command('format', ['npx', '--no-install', 'prettier', '--check', '.'], {
            warnOnly: true,
            fix: ['npx', '--no-install', 'prettier', '--write', '.'],
            when: ({ cwd }) => (hasPrettier(cwd) ? null : 'no Prettier config'),
          }),
          command('lockfile', ['npm', 'ls', '--depth=0']),
          commandIf('node_modules/.bin/knip', 'unused_deps', ['npx', '--no-install', 'knip', '--dependencies'], { warnOnly: true }),
          noDebugOutput({ pattern: /(?<![\w.])(console\.(log|debug)\(|debugger\b)/, roots: debugRoots, exts: ['.ts', '.tsx', '.js', '.jsx', '.mjs'] }),
          secretScan(),
          confidentiality({ denylist: isPublic }),
          fleetConformance(),
          licenseCheck({ public: isPublic }),
        ],
      },
      { name: 'test', steps: [command('test', test, { audit: 'strict' })] },
      { name: 'security', steps: [command('deps_audit', ['npm', 'audit', '--omit=dev', `--audit-level=${auditLevel}`])] },
    ],
  };
}

export default nextjs;
