// The allowlist ratchet: known debt is listed by file (and optionally line),
// new debt fails. One `step:path[:line]` entry per line, `#` comments.
// The file is the source of truth and diff-able in git.
import { existsSync, readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { dirname, join } from 'node:path';

export const DEFAULT_PATH = 'config/quality_allowlist.txt';

export function load(cwd, path = DEFAULT_PATH) {
  const file = join(cwd, path);
  if (!existsSync(file)) return new Set();
  return new Set(
    readFileSync(file, 'utf8')
      .split(/\r?\n/)
      .map((l) => l.replace(/#.*/, '').trim())
      .filter(Boolean)
  );
}

export function isKnown(known, step, file, line) {
  return known.has(`${step}:${file}:${line}`) || known.has(`${step}:${file}`);
}

/** Re-seed from the current violations (only after a cleanup, never to silence the gate). */
export function update(cwd, violations, path = DEFAULT_PATH) {
  const file = join(cwd, path);
  mkdirSync(dirname(file), { recursive: true });
  const lines = [...new Set(violations.map(({ step, file: f }) => `${step}:${f}`))].sort();
  writeFileSync(file, '# Known quality debt: step:path. New violations fail the gate.\n' + lines.join('\n') + '\n');
}
