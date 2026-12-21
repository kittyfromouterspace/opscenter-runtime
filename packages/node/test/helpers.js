import { mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

export function tempDir() {
  return mkdtempSync(join(tmpdir(), 'ocr-node-'));
}

export function writeFile(dir, name, content) {
  const path = join(dir, name);
  writeFileSync(path, content);
  return path;
}

/** A transport that replays responses (or throws) and records calls. */
export function scriptedTransport(responses) {
  const calls = [];
  const transport = async (url, headers, body) => {
    calls.push({ url, headers, body });
    const next = responses.length > 1 ? responses.shift() : responses[0];
    if (next instanceof Error) throw next;
    return next;
  };
  transport.calls = calls;
  return transport;
}
