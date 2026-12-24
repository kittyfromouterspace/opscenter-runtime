// gate-report.json (schema 1, identical keys to the Elixir
// QualityGate.Report) and its attestation as the `ops-center/quality-gate`
// commit status. attest refuses a dirty tree, a SHA that is not HEAD, and a
// commit that is not on a remote branch yet.
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { basename, join, resolve } from 'node:path';
import { run } from './shell.js';

export const CONTEXT = 'ops-center/quality-gate';
const SUMMARY_LINES = 5;
const SUMMARY_BYTES = 600;

export const path = (logDir) => join(logDir, 'gate-report.json');
const short = (sha) => (typeof sha === 'string' ? sha.slice(0, 9) : '?');

async function headSha(cwd, cmd) {
  const { code, output } = await cmd(['git', 'rev-parse', 'HEAD'], { cwd });
  return code === 0 ? output.trim() : null;
}

async function isDirty(cwd, cmd) {
  const { code, output } = await cmd(['git', 'status', '--porcelain'], { cwd });
  return code === 0 ? output.trim() !== '' : true;
}

// A step may give its own one-line summary (the test step's ExUnit-style
// count, which the harness reads on green runs too); otherwise non-ok steps
// get the first lines of their output.
function summary(r) {
  if (typeof r.summary === 'string' && r.summary !== '') return r.summary.slice(0, SUMMARY_BYTES);
  if (!['error', 'warning'].includes(r.status) || typeof r.output !== 'string') return null;
  return r.output.split('\n').filter(Boolean).slice(0, SUMMARY_LINES).join('\n').slice(0, SUMMARY_BYTES);
}

export async function build(gateRun, { cwd = process.cwd(), repo, toolchain = {}, cmd = run } = {}) {
  const logDir = gateRun.logDir;
  return {
    schema: 1,
    repo: String(repo || basename(resolve(cwd))),
    sha: await headSha(cwd, cmd),
    dirty: await isDirty(cwd, cmd),
    generated_at: new Date().toISOString().replace(/\.\d{3}Z$/, 'Z'),
    toolchain,
    status: gateRun.status,
    log_dir: logDir,
    cache: {},
    steps: Object.entries(gateRun.results)
      .sort(([a], [b]) => (a < b ? -1 : 1))
      .map(([name, r]) => ({
        name,
        status: r.status,
        duration_ms: r.durationMs ?? null,
        log: logDir ? join(logDir, `latest-${name}.log`) : null,
        summary: summary(r),
      })),
  };
}

export async function write(gateRun, opts = {}) {
  const report = await build(gateRun, opts);
  mkdirSync(gateRun.logDir, { recursive: true });
  writeFileSync(path(gateRun.logDir), JSON.stringify(report, null, 2));
  return report;
}

export function read(logDir) {
  try {
    return { report: JSON.parse(readFileSync(path(logDir), 'utf8')) };
  } catch (e) {
    return { reason: `${path(logDir)}: ${e.code === 'ENOENT' ? 'missing' : e.message} — run the gate first` };
  }
}

function description(report) {
  const counts = {};
  for (const s of report.steps) counts[s.status] = (counts[s.status] || 0) + 1;
  const parts = ['ok', 'warning', 'error', 'skip'].map((s) => `${counts[s] || 0} ${s}`).join(', ');
  const tests = /(\d+)\s+tests?/.exec(report.steps.find((s) => s.name === 'test')?.summary || '');
  return `gate ${report.status}: ${report.steps.length} steps (${parts})${tests ? `, ${tests[1]} tests` : ''}`.slice(0, 140);
}

/** {result: 'ok'|'skip'|'error', message} */
export async function attest(logDir, { cwd = process.cwd(), cmd = run } = {}) {
  const { report, reason } = read(logDir);
  if (!report) return { result: 'skip', message: reason };
  if (report.dirty) return { result: 'skip', message: 'the gate ran on a dirty tree — commit, re-run the gate, then attest' };
  const head = await headSha(cwd, cmd);
  if (head === null) return { result: 'skip', message: 'not a git checkout — nothing to attest' };
  if (head !== report.sha) return { result: 'skip', message: `the report is for ${short(report.sha)}, HEAD is ${short(head)} — re-run the gate` };
  const pushed = await cmd(['git', 'branch', '-r', '--contains', report.sha], { cwd });
  if (pushed.code !== 0) return { result: 'skip', message: `could not check whether ${short(report.sha)} is pushed: ${pushed.output.trim()}` };
  if (pushed.output.trim() === '') return { result: 'skip', message: `${short(report.sha)} is not on a remote branch yet — push, then attest` };
  const state = report.status === 'ok' ? 'success' : 'failure';
  const posted = await cmd(
    ['gh', 'api', '--method', 'POST', `repos/{owner}/{repo}/statuses/${report.sha}`, '-f', `state=${state}`, '-f', `context=${CONTEXT}`, '-f', `description=${description(report)}`],
    { cwd }
  );
  if (posted.code === 127) return { result: 'skip', message: 'gh is not installed — cannot post the commit status' };
  if (posted.code !== 0) return { result: 'error', message: `gh api failed: ${posted.output.trim()}` };
  return { result: 'ok', message: `${CONTEXT}: ${state} on ${short(report.sha)}` };
}
