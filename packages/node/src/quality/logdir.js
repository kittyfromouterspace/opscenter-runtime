// Where a gate writes its logs and gate-report.json. It must be the dir the
// OpsCenter coding-agent harness reads: OpsCenter.Runtime.QualityGate.
// default_log_dir/1 = <System.tmp_dir!>/quality-gate/<basename>-<hash>, hash =
// :erlang.phash2(abs_path, 0x100000000) as 8 lowercase hex digits. phash2
// can't be reproduced outside the VM, so, in order:
//   1. QUALITY_GATE_LOG_DIR: the dir handed over by the caller;
//   2. erl on PATH: compute the hash exactly;
//   3. otherwise sha1(abs path), flagged inexact so the CLI can warn that the
//      harness won't find the report there.
import { createHash } from 'node:crypto';
import { accessSync, constants, realpathSync, statSync } from 'node:fs';
import { basename, join, resolve } from 'node:path';
import { run } from './shell.js';

/** System.tmp_dir!/0: the first writable dir of TMPDIR, TEMP, TMP, /tmp. */
export function tmpRoot(env = process.env) {
  for (const d of [env.TMPDIR, env.TEMP, env.TMP, '/tmp']) {
    if (!d) continue;
    try {
      if (statSync(d).isDirectory()) {
        accessSync(d, constants.W_OK);
        return d.length > 1 ? d.replace(/\/+$/, '') : d;
      }
    } catch {
      // not there or not writable: try the next one
    }
  }
  return '/tmp';
}

/**
 * The harness hashes the checkout path as given; Node's process.cwd() has
 * symlinks resolved. Use $PWD (unresolved) when it is the same directory.
 */
export function givenPath(cwd, env = process.env) {
  const abs = resolve(cwd);
  if (!env.PWD) return abs;
  try {
    if (realpathSync(env.PWD) === realpathSync(abs)) return resolve(env.PWD);
  } catch {
    // $PWD is gone or unreadable: use cwd
  }
  return abs;
}

const fallbackHash = (abs) => createHash('sha1').update(abs).digest('hex').slice(0, 8);

const ERL_EVAL =
  '[P] = init:get_plain_arguments(), io:format("~8.16.0b", [erlang:phash2(unicode:characters_to_binary(P), 16#100000000)]), halt().';

/** {dir, exact, source: 'QUALITY_GATE_LOG_DIR' | 'erl' | 'fallback'} */
export async function resolveLogDir(cwd, { env = process.env } = {}) {
  if (env.QUALITY_GATE_LOG_DIR) return { dir: env.QUALITY_GATE_LOG_DIR, exact: true, source: 'QUALITY_GATE_LOG_DIR' };
  const abs = givenPath(cwd, env);
  const root = join(tmpRoot(env), 'quality-gate');
  const erl = await run(['erl', '-noshell', '-eval', ERL_EVAL, '-extra', abs], { env });
  const hash = erl.code === 0 ? erl.output.trim() : '';
  if (/^[0-9a-f]{8}$/.test(hash)) return { dir: join(root, `${basename(abs)}-${hash}`), exact: true, source: 'erl' };
  return { dir: join(root, `${basename(abs)}-${fallbackHash(abs)}`), exact: false, source: 'fallback' };
}

/** Sync, no erl: QUALITY_GATE_LOG_DIR or the fallback formula. */
export function defaultLogDir(cwd, env = process.env) {
  if (env.QUALITY_GATE_LOG_DIR) return env.QUALITY_GATE_LOG_DIR;
  const abs = givenPath(cwd, env);
  return join(tmpRoot(env), 'quality-gate', `${basename(abs)}-${fallbackHash(abs)}`);
}
