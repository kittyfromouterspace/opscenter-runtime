#!/usr/bin/env node
// Fetch the OpsCenter secret bundle once, then run the real server with it:
//
//   opscenter-runtime-exec [--logs] [--heartbeat <s>] [--metrics <s>] -- node server.js
//
// Node cannot exec(), so this stays as a thin parent: it spawns the command
// with the bundle and OPSCENTER_RUNTIME_BOOTSTRAPPED=1 in its environment,
// forwards SIGTERM/SIGINT/SIGHUP, and exits with the child's code (128+n when
// the child dies of a signal). Options:
//   --logs            copy every stdout/stderr line to the host's log store,
//                     still passing it through: JSON to VictoriaLogs when
//                     VICTORIALOGS_URL is set (component stdout/stderr,
//                     stderr as `error`), UDP syslog otherwise (B-62)
//   --syslog          the same as --logs (its older name)
//   --heartbeat <s>   send a heartbeat every <s> seconds
//   --metrics <s>     push metrics every <s> seconds
// Without a boot token it just runs the command (local development).
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { constants } from 'node:os';
import { Bootstrap } from '../src/bootstrap.js';
import { createLogger } from '../src/victorialogs.js';
import { sendOnce } from '../src/heartbeat.js';
import { pushOnce } from '../src/metrics.js';

function parse(argv) {
  const opts = { logs: false, heartbeat: 0, metrics: 0, command: [] };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--') {
      opts.command = argv.slice(i + 1);
      break;
    } else if (a === '--logs' || a === '--syslog') opts.logs = true;
    else if (a === '--heartbeat' || a === '--metrics') opts[a.slice(2)] = Number(argv[++i]) || 0;
    else {
      opts.command = argv.slice(i);
      break;
    }
  }
  return opts;
}

const opts = parse(process.argv.slice(2));
if (opts.command.length === 0) {
  process.stderr.write('usage: opscenter-runtime-exec [--logs] [--heartbeat <s>] [--metrics <s>] -- <command> [args...]\n');
  process.exit(2);
}

try {
  await new Bootstrap().apply();
} catch (e) {
  process.stderr.write(`${e.message}\n`);
  process.exit(1);
}

const log = opts.logs ? createLogger() : null;
const child = spawn(opts.command[0], opts.command.slice(1), {
  env: process.env,
  stdio: ['inherit', log ? 'pipe' : 'inherit', log ? 'pipe' : 'inherit'],
});

if (log) {
  for (const [stream, out, severity, component] of [
    [child.stdout, process.stdout, 'info', 'stdout'],
    [child.stderr, process.stderr, 'error', 'stderr'],
  ]) {
    createInterface({ input: stream, crlfDelay: Infinity }).on('line', (line) => {
      out.write(line + '\n');
      if (line.trim() !== '') log.send(line, severity, { component });
    });
  }
}

const timers = [];
if (opts.heartbeat > 0) timers.push(setInterval(() => void sendOnce(), opts.heartbeat * 1000));
if (opts.metrics > 0) timers.push(setInterval(() => void pushOnce(), opts.metrics * 1000));
timers.forEach((t) => t.unref());

for (const signal of ['SIGTERM', 'SIGINT', 'SIGHUP']) {
  process.on(signal, () => {
    if (child.exitCode === null && child.signalCode === null) child.kill(signal);
  });
}

child.on('error', (e) => {
  process.stderr.write(`opscenter-runtime-exec: ${opts.command[0]}: ${e.message}\n`);
  process.exit(127);
});

child.on('exit', (code, signal) => {
  timers.forEach(clearInterval);
  const status = code ?? 128 + (constants.signals[signal] ?? 1);
  // Let piped output drain, then ship the last lines (at most 2 s).
  setImmediate(async () => {
    if (log) {
      await Promise.race([Promise.resolve(log.close()), new Promise((r) => setTimeout(r, 2000).unref())]);
    }
    process.exit(status);
  });
});
