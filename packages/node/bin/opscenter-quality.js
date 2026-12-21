#!/usr/bin/env node
// The quality gate for Node repos (docs/quality-gate.md):
//
//   opscenter-quality gate      run every step, write gate-report.json, try to attest
//   opscenter-quality fix       run the fixable steps (sequentially)
//   opscenter-quality attest    post the ops-center/quality-gate commit status
//   opscenter-quality list      list the steps
//   opscenter-quality <step>    run one step on its own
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
import { runGate, runFix, runOne, formatReport, planned } from '../src/quality/gate.js';
import * as report from '../src/quality/report.js';
import { defaultLogDir } from '../src/quality/logdir.js';
import { laravel } from '../src/quality/presets/laravel.js';
import { nextjs } from '../src/quality/presets/nextjs.js';
import * as quality from '../src/quality/index.js';

const cwd = process.cwd();
const configPath = process.env.OPSCENTER_QUALITY_CONFIG || join(cwd, 'quality.config.mjs');
const [cmd = 'gate', ...rest] = process.argv.slice(2);

if (!existsSync(configPath)) {
  process.stderr.write(`no ${configPath} — see docs/quality-gate.md\n`);
  process.exit(2);
}
const exported = (await import(pathToFileURL(configPath).href)).default;
const config = typeof exported === 'function' ? await exported({ presets: { laravel, nextjs }, steps: quality }) : exported;
const toolchain = { node: process.versions.node, ...(config.toolchain ? await config.toolchain() : {}) };
const logDir = defaultLogDir(cwd);

switch (cmd) {
  case 'gate': {
    const gateRun = await runGate(config, { cwd, logDir, toolchain });
    await report.write(gateRun, { cwd, repo: config.repo, toolchain });
    process.stdout.write(formatReport(gateRun) + '\n');
    process.stdout.write(`report: ${report.path(logDir)}\n`);
    const a = await report.attest(logDir, { cwd });
    process.stdout.write(`attest: ${a.result} — ${a.message}\n`);
    process.exitCode = gateRun.status === 'ok' ? 0 : 1;
    break;
  }
  case 'fix': {
    const fixed = await runFix(config, { cwd });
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
    break;
  default: {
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
