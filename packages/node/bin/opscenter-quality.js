#!/usr/bin/env node
// The quality gate for Node repos (docs/quality-gate.md):
//
//   opscenter-quality gate       run every step, write gate-report.json, try to attest
//   opscenter-quality <profile>  run a named subset (the config's `profiles`,
//                                e.g. precommit, prepush); writes no report
//   opscenter-quality fix        run the fixable steps (sequentially)
//   opscenter-quality attest     post the ops-center/quality-gate commit status
//   opscenter-quality list       list the steps and profiles
//   opscenter-quality <step>     run one step on its own
//   opscenter-quality help
//
// Logs and the report go to the dir the OpsCenter agent harness reads
// (QUALITY_GATE_LOG_DIR, else the Erlang-hashed dir via erl; see logdir.js).
// QUALITY_NO_ATTEST=1: the gate doesn't post the commit status.
//
// Exit codes go through process.exitCode rather than process.exit(), so
// buffered output is never cut short.
//
// Steps come from the repo's quality.config.mjs. Its default export is the
// config {repo, phases: [{name, blocking?, steps: [...]}]}, or a function
// ({presets, steps}) => config, so a repo can use the presets without
// importing this package by name (e.g. when it runs from a checkout).
import { existsSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { runGate, runFix, runOne, formatReport, planned, subset } from '../src/quality/gate.js';
import * as report from '../src/quality/report.js';
import { resolveLogDir } from '../src/quality/logdir.js';
import { laravel } from '../src/quality/presets/laravel.js';
import { nextjs } from '../src/quality/presets/nextjs.js';
import * as quality from '../src/quality/index.js';

const cwd = process.cwd();
const configPath = process.env.OPSCENTER_QUALITY_CONFIG || join(cwd, 'quality.config.mjs');
const [cmd = 'gate'] = process.argv.slice(2);

const HELP = `opscenter-quality gate | <profile> | <step> | fix | attest | list | help
  env: QUALITY_GATE_LOG_DIR (log/report dir), QUALITY_NO_ATTEST=1
`;
if (['help', '-h', '--help'].includes(cmd)) {
  process.stdout.write(HELP);
  process.exit(0);
}

if (!existsSync(configPath)) {
  process.stderr.write(`no ${configPath} — see docs/quality-gate.md\n`);
  process.exit(2);
}
const exported = (await import(pathToFileURL(configPath).href)).default;
const config = typeof exported === 'function' ? await exported({ presets: { laravel, nextjs }, steps: quality }) : exported;
const toolchain = { node: process.versions.node, ...(config.toolchain ? await config.toolchain() : {}) };
const resolved = await resolveLogDir(cwd);
const logDir = resolved.dir;
if (!resolved.exact && ['gate', 'attest'].includes(cmd)) {
  process.stderr.write(`warning: erl not found and QUALITY_GATE_LOG_DIR unset; logs go to ${logDir},\n         which the OpsCenter agent harness won't find (it computes the dir with :erlang.phash2).\n`);
}
const profiles = config.profiles || {};

switch (cmd) {
  case 'gate': {
    const gateRun = await runGate(config, { cwd, logDir, toolchain, ownReport: true });
    await report.write(gateRun, { cwd, repo: config.repo, toolchain });
    process.stdout.write(formatReport(gateRun) + '\n');
    process.stdout.write(`report: ${report.path(logDir)}\n`);
    if (process.env.QUALITY_NO_ATTEST !== '1') {
      const a = await report.attest(logDir, { cwd });
      process.stdout.write(`attest: ${a.result} — ${a.message}\n`);
    }
    process.exitCode = gateRun.status === 'ok' ? 0 : 1;
    break;
  }
  case 'fix': {
    const fixed = await runFix(config, { cwd, logDir });
    for (const f of fixed) process.stdout.write(`${f.code === 0 ? '✓' : '✗'} fix ${f.name}\n${f.code === 0 ? '' : f.output}`);
    process.stdout.write('Fixes are not verification: commit, then run the gate.\n');
    process.exitCode = fixed.every((f) => f.code === 0) ? 0 : 1;
    break;
  }
  case 'attest': {
    const a = await report.attest(logDir, { cwd });
    process.stdout.write(`attest: ${a.result} — ${a.message}\n`);
    process.exitCode = a.result === 'error' ? 1 : 0;
    break;
  }
  case 'list':
    for (const s of planned(config)) process.stdout.write(`${s.name}${s.fix ? ' (fixable)' : ''}\n`);
    for (const [p, names] of Object.entries(profiles)) process.stdout.write(`${p}: ${names.join(' ')} (profile)\n`);
    break;
  default: {
    if (Object.hasOwn(profiles, cmd)) {
      // A subset never writes gate-report.json: only a full gate owns the verdict.
      const subRun = await runGate(subset(config, profiles[cmd]), { cwd, logDir, toolchain });
      process.stdout.write(formatReport(subRun) + '\n');
      process.exitCode = subRun.status === 'ok' ? 0 : 1;
      break;
    }
    const r = await runOne(config, cmd, { cwd, logDir });
    if (!r) {
      process.stderr.write(`unknown step ${cmd}; known: ${planned(config).map((s) => s.name).join(', ')}\n`);
      process.exitCode = 2;
      break;
    }
    process.stdout.write(`${r.status}: ${cmd}\n${r.output ?? ''}\n`);
    process.exitCode = r.status === 'error' ? 1 : 0;
  }
}
