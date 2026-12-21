import { execFileSync } from 'node:child_process';
import { mkdirSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { tempDir } from './helpers.js';

/** A committed git repo with the given files. */
export function gitRepo(files = {}) {
  const dir = tempDir();
  const git = (...a) => execFileSync('git', a, { cwd: dir, stdio: 'pipe' }).toString();
  git('init', '-q', '-b', 'main');
  git('config', 'user.email', 't@example.com');
  git('config', 'user.name', 't');
  for (const [rel, content] of Object.entries(files)) {
    mkdirSync(dirname(join(dir, rel)), { recursive: true });
    writeFileSync(join(dir, rel), content);
  }
  if (Object.keys(files).length) {
    git('add', '-A');
    git('commit', '-qm', 'init');
  }
  return { dir, git };
}

export const step = (name, result, extra = {}) => ({ name, run: async () => (typeof result === 'function' ? result() : result), ...extra });
