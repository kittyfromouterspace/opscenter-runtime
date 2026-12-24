// Nothing deployment-specific in the tracked tree — port of the Elixir
// OpsCenter.Runtime.QualityGate.Steps.Confidentiality (same rules, same
// allowlist file, same denylist variables, same output).
//
// Built-in rules: tracked .opencode/ .claude/ .serena/; *.db *.sqlite
// *.sqlite3; /home/<name>/ paths (generic users fine); public IPv4 literals.
// Operator denylist (never committed): OPS_CENTER_DENYLIST_FILE or
// OPS_CENTER_DENYLIST, one case-insensitive regex per line; hits are reported
// by pattern number, never by text. Without one: warning locally, error in CI.
// `denylist: false` is for a private app repo whose own organisation names are
// expected in it: built-in rules only, and no denylist warning.
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { trackedFiles } from './shell.js';

const ALLOWLIST = 'config/confidentiality_allowlist.txt';
const SESSION_DIRS = ['.opencode/', '.claude/', '.serena/'];
const DB_EXTS = ['.db', '.sqlite', '.sqlite3'];
const GENERIC_HOMES = new Set(['app', 'user', 'runner', 'ubuntu', 'node', 'build', 'builder', 'deploy', 'www-data', 'nobody', 'USER']);
const RESOLVERS = new Set(['1.1.1.1', '1.0.0.1', '8.8.8.8', '8.8.4.4', '9.9.9.9', '149.112.112.112']);
const IPV4 = /(?<![\w.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?![\w.]*\d)(?!\.\d)/g;
const HOME = /\/home\/([A-Za-z_][A-Za-z0-9_.-]*)\//g;

const ipInt = ([a, b, c, d]) => ((a << 24) >>> 0) + (b << 16) + (c << 8) + d;

function globRegex(glob) {
  const escaped = glob.replace(/[.+^${}()|[\]\\?]/g, '\\$&').replace(/\*\*/g, '\u0000').replace(/\*/g, '[^/]*').replace(/\u0000/g, '.*');
  return new RegExp(`^${escaped}$`);
}

function loadAllowlist(cwd) {
  const allow = { ips: [], paths: [], homes: new Set() };
  const file = join(cwd, ALLOWLIST);
  if (!existsSync(file)) return allow;
  for (const raw of readFileSync(file, 'utf8').split(/\r?\n/)) {
    const line = raw.split('#')[0].trim();
    const [kind, value] = line.split(/\s+/, 2);
    if (!value) continue;
    if (kind === 'ip') {
      const [addr, bits = '32'] = value.split('/');
      const octets = addr.split('.').map(Number);
      if (octets.length === 4 && octets.every((n) => n >= 0 && n <= 255)) allow.ips.push([ipInt(octets), Number(bits)]);
    } else if (kind === 'path') allow.paths.push(globRegex(value));
    else if (kind === 'home') allow.homes.add(value);
  }
  return allow;
}

function loadDenylist(env) {
  let content = null;
  if (env.OPS_CENTER_DENYLIST_FILE) {
    try {
      content = readFileSync(env.OPS_CENTER_DENYLIST_FILE, 'utf8');
    } catch (e) {
      return { error: `FAIL: cannot read OPS_CENTER_DENYLIST_FILE (${e.code || e.message})` };
    }
  } else if (env.OPS_CENTER_DENYLIST) content = env.OPS_CENTER_DENYLIST;
  if (content === null) return { list: null };
  const list = [];
  const lines = content.split(/\r?\n/).map((l) => l.trim()).filter((l) => l && !l.startsWith('#'));
  for (const [i, pattern] of lines.entries()) {
    try {
      list.push([i + 1, new RegExp(pattern, 'i')]);
    } catch {
      return { error: `FAIL: invalid denylist pattern #${i + 1}` };
    }
  }
  return { list };
}

function global([a, b, c]) {
  return !(
    a === 0 || a === 10 || a === 127 || a >= 224 ||
    (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168) ||
    (a === 100 && b >= 64 && b <= 127) || (a === 192 && b === 0 && c === 2) ||
    (a === 198 && b === 51 && c === 100) || (a === 203 && b === 0 && c === 113) || (a === 198 && (b === 18 || b === 19))
  );
}

function publicIp(literal, octets, allow) {
  if (octets.some((n) => n > 255)) return false;
  if (RESOLVERS.has(literal)) return false;
  if (!global(octets)) return false;
  const int = ipInt(octets);
  return !allow.ips.some(([net, bits]) => {
    const mask = bits === 0 ? 0 : (~((1 << (32 - bits)) - 1)) >>> 0;
    return ((int & mask) >>> 0) === ((net & mask) >>> 0);
  });
}

function lineHits(line, where, denylist, allow) {
  const hits = [];
  if ([...line.matchAll(HOME)].some(([, name]) => !GENERIC_HOMES.has(name) && !allow.homes.has(name))) hits.push(`${where}: home-directory path`);
  if ([...line.matchAll(IPV4)].some(([lit, ...o]) => publicIp(lit, o.slice(0, 4).map(Number), allow))) hits.push(`${where}: public IPv4 literal`);
  for (const [n, re] of denylist || []) if (re.test(line)) hits.push(`${where}: denylist pattern #${n}`);
  return hits;
}

const isCi = (env) => !['', '0', 'false', undefined].includes(env.CI);

export function confidentiality({ denylist: useDenylist = true } = {}) {
  return {
    name: 'confidentiality',
    async run({ cwd, env }) {
      const all = await trackedFiles(cwd);
      if (!all || all.length === 0) return { status: 'error', output: 'FAIL: git ls-files listed nothing — not a git checkout?' };
      const deny = useDenylist ? loadDenylist(env) : { list: [] };
      if (deny.error) return { status: 'error', output: deny.error };
      const allow = loadAllowlist(cwd);
      const files = all.filter((rel) => !allow.paths.some((re) => re.test(rel)));
      const hits = [];
      for (const rel of files) {
        if (SESSION_DIRS.some((d) => rel.startsWith(d))) hits.push(`${rel}: tracked agent/session file`);
        if (DB_EXTS.some((e) => rel.endsWith(e))) hits.push(`${rel}: tracked local database file`);
        for (const [n, re] of deny.list || []) if (re.test(rel)) hits.push(`${rel}: path matches denylist pattern #${n}`);
        let content;
        try {
          content = readFileSync(join(cwd, rel), 'utf8');
        } catch {
          continue;
        }
        if (content.includes('\0')) continue;
        content.split('\n').forEach((line, i) => hits.push(...lineHits(line, `${rel}:${i + 1}`, deny.list, allow)));
      }
      if (hits.length) {
        return {
          status: 'error',
          output: `FAIL: ${hits.length} confidentiality finding(s) in ${files.length} tracked files:\n${hits.join('\n')}\n\nRemove the content, or add an intentional exception to ${ALLOWLIST}.`,
        };
      }
      if (!useDenylist) return { status: 'ok', output: `${files.length} tracked files clean (built-in rules; denylist off for this private repo)` };
      if (deny.list === null) {
        return isCi(env)
          ? { status: 'error', output: `FAIL: no denylist configured in CI — set OPS_CENTER_DENYLIST (secret) or OPS_CENTER_DENYLIST_FILE.\n${files.length} tracked files passed the built-in rules` }
          : { status: 'warning', output: `WARNING: no denylist configured (OPS_CENTER_DENYLIST_FILE / OPS_CENTER_DENYLIST); only built-in rules ran. ${files.length} tracked files clean.` };
      }
      return { status: 'ok', output: `${files.length} tracked files clean (built-in rules + ${deny.list.length} denylist patterns)` };
    },
  };
}
