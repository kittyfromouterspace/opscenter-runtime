// Boot-time secret bundle bootstrap — same rules as the Elixir
// OpsCenter.Runtime.Secrets, the PHP Bootstrap and the Python package:
//
//  - Activation: the boot token is the switch. No readable, non-empty
//    /run/ops/boot-token → silent no-op (null). Token but no endpoint
//    (OPS_CENTER_URL env or /run/ops/endpoint) → no-op.
//  - Token + endpoint → POST {url}/api/internal/secrets/bundle with the token
//    as bearer; retry ladder 1, 3, 8, 20, 50, 120 s (rides out a control-plane
//    swap); then the one-shot offline fallback /var/lib/ops/bundle-fallback;
//    then throw (fail closed).
//  - The fallback is deleted only after a successful apply; a malformed one is
//    kept. A live success deletes any stale fallback unread.
//  - The URL must pass the URL policy; otherwise nothing is sent.
//  - Every key is applied to the env object (process.env by default) and
//    OPSCENTER_RUNTIME_BOOTSTRAPPED=1 is set, so children started with this
//    environment skip the fetch.
import { readFileSync, rmSync } from 'node:fs';
import { setTimeout as delay } from 'node:timers/promises';
import { assertAllowed } from './url-policy.js';
import { fetchTransport } from './transport.js';

export const DEFAULT_RETRY_DELAYS = Object.freeze([1, 3, 8, 20, 50, 120]);
export const BOOTSTRAPPED_ENV = 'OPSCENTER_RUNTIME_BOOTSTRAPPED';

function readTrimmed(path) {
  try {
    const value = readFileSync(path, 'utf8').trim();
    return value === '' ? null : value;
  } catch {
    return null;
  }
}

export class Bootstrap {
  constructor({
    transport = fetchTransport,
    env = process.env,
    tokenPath = env.OPSCENTER_BOOT_TOKEN_PATH || '/run/ops/boot-token',
    endpointPath = '/run/ops/endpoint',
    fallbackPath = env.OPSCENTER_FALLBACK_PATH || '/var/lib/ops/bundle-fallback',
    retry = DEFAULT_RETRY_DELAYS,
    sleep = (seconds) => delay(seconds * 1000),
  } = {}) {
    Object.assign(this, { transport, env, tokenPath, endpointPath, fallbackPath, retry: [...retry], sleep });
  }

  /** @returns the applied bundle, {} when a parent already applied it, null when inactive. */
  async apply() {
    const token = readTrimmed(this.tokenPath);
    if (token === null) return null;

    const url = this.env.OPS_CENTER_URL || readTrimmed(this.endpointPath);
    if (!url) return null;

    if (this.env[BOOTSTRAPPED_ENV] === '1') return {};

    const endpoint = `${url.trim().replace(/\/+$/, '')}/api/internal/secrets/bundle`;
    try {
      assertAllowed(endpoint, this.env);
    } catch (e) {
      throw new Error(`OpsCenter bootstrap: ${e.message} — refusing to boot`);
    }

    const bundle = (await this.fetchBundle(endpoint, token)) ?? this.readFallback();
    if (bundle === null) {
      throw new Error(
        `OpsCenter bootstrap: bundle fetch failed and no usable fallback at ${this.fallbackPath} — refusing to boot`
      );
    }

    for (const [key, value] of Object.entries(bundle)) this.env[key] = String(value);
    rmSync(this.fallbackPath, { force: true });
    this.env[BOOTSTRAPPED_ENV] = '1';
    return bundle;
  }

  async fetchBundle(endpoint, token) {
    for (const wait of [null, ...this.retry]) {
      if (wait !== null) await this.sleep(wait);
      try {
        const { status, body } = await this.transport(
          endpoint,
          { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
          '{}'
        );
        if (status >= 200 && status < 300) {
          const decoded = JSON.parse(body);
          if (decoded && typeof decoded.bundle === 'object' && decoded.bundle !== null) return decoded.bundle;
        }
      } catch {
        // next attempt
      }
    }
    return null;
  }

  readFallback() {
    try {
      const decoded = JSON.parse(readFileSync(this.fallbackPath, 'utf8'));
      const bundle = decoded?.bundle;
      return bundle && typeof bundle === 'object' && Object.keys(bundle).length > 0 ? bundle : null;
    } catch {
      return null;
    }
  }
}

let ran = false;

/** Idempotent entry point for app code (e.g. the first import of a server). */
export async function run(options) {
  if (ran) return null;
  ran = true;
  return new Bootstrap(options).apply();
}

export function resetRun() {
  ran = false;
}
