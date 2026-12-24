// Run a command without a shell: argv in, {code, output} out (stdout and
// stderr interleaved). A missing executable is code 127 with a message,
// never a throw, so a step can report it.
import { spawn } from 'node:child_process';

export function run(argv, { cwd, env = process.env, input } = {}) {
  return new Promise((resolve) => {
    let output = '';
    let child;
    try {
      child = spawn(argv[0], argv.slice(1), { cwd, env, stdio: [input === undefined ? 'ignore' : 'pipe', 'pipe', 'pipe'] });
    } catch (e) {
      resolve({ code: 127, output: `${argv[0]}: ${e.message}` });
      return;
    }
    child.stdout.on('data', (d) => (output += d));
    child.stderr.on('data', (d) => (output += d));
    if (input !== undefined) child.stdin.end(input);
    child.on('error', (e) => resolve({ code: 127, output: output + `${argv[0]}: ${e.code === 'ENOENT' ? 'not installed or not on PATH' : e.message}` }));
    child.on('close', (code, signal) => resolve({ code: code ?? 128, output: signal ? output + `\nkilled by ${signal}` : output }));
  });
}

/** Tracked regular files (git ls-files), relative paths. */
export async function trackedFiles(cwd) {
  const { code, output } = await run(['git', 'ls-files', '-z', '--cached'], { cwd });
  if (code !== 0) return null;
  return output.split('\0').filter(Boolean);
}
