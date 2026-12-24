// The runner (port of OpsCenter.Runtime.QualityGate): phases in order, the
// steps of a phase in parallel; a phase marked `blocking` (compile) halts the
// run when it errors, every other failure is reported and the rest still runs.
// Per-step timestamped logs plus `latest-<step>.log` symlinks in the
// checkout's own log dir; skipped steps lose their stale symlink. The Auditor
// row comes last.
import { existsSync, mkdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { audit, ROW } from './auditor.js';
import { defaultLogDir } from './logdir.js';
import { path as reportPath } from './report.js';

const MARK = { ok: '✓', warning: '⚠', error: '✗', skip: '↷' };

function writeLog(logDir, name, output) {
  mkdirSync(logDir, { recursive: true });
  const file = join(logDir, `${name}-${new Date().toISOString().replace(/[:]/g, '-')}.log`);
  writeFileSync(file, output ?? '');
  const link = join(logDir, `latest-${name}.log`);
  rmSync(link, { force: true });
  symlinkSync(file, link);
}

function dropLog(logDir, name) {
  rmSync(join(logDir, `latest-${name}.log`), { force: true });
}

async function runStep(step, ctx) {
  const started = Date.now();
  let result;
  try {
    result = await step.run(ctx);
  } catch (e) {
    result = { status: 'error', output: `FAIL: ${step.name} crashed: ${e.stack || e.message}` };
  }
  if (!result || !['ok', 'warning', 'error', 'skip'].includes(result.status)) {
    result = { status: 'error', output: `FAIL: ${step.name} returned no valid result: ${JSON.stringify(result)}` };
  }
  return { ...result, durationMs: Date.now() - started };
}

const NUMERIC = /^\d+(\.\d+)*$/;

/**
 * Pins from .tool-versions (`nodejs`, `php`, …) against the running
 * toolchain. A different major or minor is an error; a patch-level
 * difference (same major.minor) is a warning. A pin with fewer parts is a
 * prefix (`22` takes any 22.x, `8.4` any 8.4.x). Non-numeric pins (`system`,
 * `ref:…`) compare exactly.
 */
export function toolchainDrift(cwd, actual) {
  const errors = [];
  const warnings = [];
  const file = join(cwd, '.tool-versions');
  if (!existsSync(file)) return { errors, warnings };
  for (const line of readFileSync(file, 'utf8').split(/\r?\n/)) {
    const [tool, want] = line.replace(/#.*/, '').trim().split(/\s+/);
    const key = tool === 'nodejs' ? 'node' : tool;
    if (!want || !(key in actual)) continue;
    const found = String(actual[key]);
    if (found === want) continue;
    const msg = `${tool} ${want} pinned in .tool-versions, found ${found}`;
    if (!NUMERIC.test(want) || !NUMERIC.test(found)) {
      errors.push(msg);
      continue;
    }
    const w = want.split('.');
    const f = found.split('.');
    if (w.every((part, i) => part === f[i])) continue; // a shorter pin is a prefix
    if (w[0] === f[0] && w[1] === f[1]) warnings.push(`${msg} (patch-level difference)`);
    else errors.push(msg);
  }
  return { errors, warnings };
}

/** The pins that block the gate (major/minor drift). */
export function toolchainMismatch(cwd, actual) {
  return toolchainDrift(cwd, actual).errors;
}

/** The config cut down to the named steps (a profile), phases and blocking kept. */
export function subset(config, names) {
  const want = new Set(names);
  return { ...config, phases: config.phases.map((p) => ({ ...p, steps: p.steps.filter((s) => want.has(s.name)) })).filter((p) => p.steps.length) };
}

export function planned(config) {
  return config.phases.flatMap((p) => p.steps);
}

/**
 * Run every phase. `ownReport`: this run owns gate-report.json (a full gate),
 * so the previous one is removed before any step runs — a crash must never
 * leave an old verdict for the harness to read as this run's.
 */
export async function runGate(config, { cwd = process.cwd(), env = process.env, logDir = defaultLogDir(cwd, env), toolchain = {}, ownReport = false } = {}) {
  const results = {};
  const ctx = { cwd, env, logDir };
  if (ownReport) rmSync(reportPath(logDir), { force: true });
  const drift = toolchainDrift(cwd, toolchain);
  if (drift.errors.length) {
    const output = `FAIL: ${[...drift.errors, ...drift.warnings].join('; ')}`;
    writeLog(logDir, 'toolchain', output);
    return { status: 'failed', results: { toolchain: { status: 'error', output, summary: drift.errors.join('; '), durationMs: 0 } }, logDir, findings: [], toolchainError: true };
  }
  if (drift.warnings.length) {
    const summary = drift.warnings.join('; ');
    results.toolchain = { status: 'warning', output: `WARNING: ${summary}`, summary, durationMs: 0 };
    writeLog(logDir, 'toolchain', results.toolchain.output);
  }
  let halted = null;
  for (const phase of config.phases) {
    if (halted) {
      for (const step of phase.steps) {
        results[step.name] = { status: 'skip', output: `skipped: ${halted} failed (the only blocking step)`, durationMs: 0 };
        dropLog(logDir, step.name);
      }
      continue;
    }
    const rows = await Promise.all(phase.steps.map((step) => runStep(step, ctx)));
    phase.steps.forEach((step, i) => {
      results[step.name] = rows[i];
      if (rows[i].status === 'skip') dropLog(logDir, step.name);
      else writeLog(logDir, step.name, rows[i].output);
    });
    if (phase.blocking && rows.some((r) => r.status === 'error')) halted = phase.steps.map((s) => s.name).join('/');
  }
  const status = Object.values(results).some((r) => r.status === 'error') ? 'failed' : 'ok';
  const findings = audit(planned(config), results, status);
  const auditStatus = findings.some((f) => f.severity === 'error') ? 'error' : findings.length ? 'warning' : 'ok';
  const auditOut = findings.length ? findings.map((f) => `${f.severity}: ${f.step}: ${f.kind}: ${f.detail}`).join('\n') : 'OK: every planned step reported, verdict consistent';
  results[ROW] = { status: auditStatus, output: auditOut, durationMs: 0 };
  writeLog(logDir, ROW, auditOut);
  return { status: auditStatus === 'error' ? 'failed' : status, results, logDir, findings };
}

/** Run fixable steps sequentially (two concurrent rewriters are a race). */
export async function runFix(config, { cwd = process.cwd(), env = process.env, logDir = defaultLogDir(cwd, env) } = {}) {
  const out = [];
  for (const step of planned(config)) {
    if (!step.fix) continue;
    const r = await step.fix({ cwd, env, logDir });
    out.push({ name: step.name, code: r.code, output: r.output });
  }
  return out;
}

export async function runOne(config, name, { cwd = process.cwd(), env = process.env, logDir = defaultLogDir(cwd, env) } = {}) {
  const step = planned(config).find((s) => s.name === name);
  if (!step) return null;
  const r = await runStep(step, { cwd, env, logDir });
  if (r.status === 'skip') dropLog(logDir, name);
  else writeLog(logDir, name, r.output);
  return r;
}

export function formatReport(gateRun) {
  const lines = [];
  for (const [name, r] of Object.entries(gateRun.results)) {
    lines.push(`${MARK[r.status]} ${name}`);
    if (['error', 'warning'].includes(r.status)) lines.push(...String(r.output).trimEnd().split('\n').map((l) => `    ${l}`));
  }
  lines.push(`logs: ${gateRun.logDir}/latest-<step>.log`);
  lines.push(gateRun.status === 'ok' ? '== OK ==' : '== FAILED ==');
  return lines.join('\n');
}
