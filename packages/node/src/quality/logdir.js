import { createHash } from 'node:crypto';
import { tmpdir } from 'node:os';
import { basename, join, resolve } from 'node:path';

// ${TMPDIR:-/tmp}/quality-gate/<repo dir>-<8 hex>: one log dir per checkout,
// so repos and worktrees never share `latest-<step>.log` symlinks.
export function defaultLogDir(cwd) {
  const abs = resolve(cwd);
  const hash = createHash('sha256').update(abs).digest('hex').slice(0, 8);
  return join(process.env.TMPDIR || tmpdir(), 'quality-gate', `${basename(abs)}-${hash}`);
}
