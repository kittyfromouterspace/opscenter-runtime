// Application logs → JSON lines to the host's VictoriaLogs (`/insert/jsonline`),
// the contract of the Elixir OpsCenter.Runtime.VictoriaLogsLogger (B-313):
//   _msg, _time, level, service, host, source "app", component, artifact_hash,
//   environment, env_pair (B-64, when OpsCenter sets them)
// service is the project slug (HEARTBEAT_PROJECT_SLUG) first, so OpsCenter files
// the lines under the project; OPSCENTER_APP_NAME names the process (component).
// Without a usable VICTORIALOGS_URL the logs go out as UDP syslog (syslog.js);
// a failed POST hands its lines to that syslog fallback.
import { hostname as osHostname } from 'node:os';
import { createSyslog } from './syslog.js';
import { fetchTransport } from './transport.js';

export const MAX_BATCH = 100;
export const FLUSH_MS = 1_000;
export const TIMEOUT_MS = 2_000;
export const DEFAULT_IDLE_BEAT_MS = 300_000;
export const IDLE_MESSAGE = '[log-shipper] idle — shipping path alive';

const LEVELS = ['debug', 'info', 'notice', 'warning', 'error', 'critical', 'alert', 'emergency'];
const ALIASES = { err: 'error', warn: 'warning', crit: 'critical', emerg: 'emergency', fatal: 'critical' };
// syslog.js has no names for these two (it takes the rest as they are).
const SYSLOG_SEVERITY = { critical: 'crit', emergency: 'emerg' };

/** `$VICTORIALOGS_URL/insert/jsonline`, or null when unset or not http(s). */
export function ingestUrl(env = process.env) {
  const raw = (env.VICTORIALOGS_URL || '').trim();
  if (raw === '') return null;
  let url;
  try {
    url = new URL(raw);
  } catch {
    return null;
  }
  if (url.protocol !== 'http:' && url.protocol !== 'https:') return null;
  return `${raw.replace(/\/+$/, '')}/insert/jsonline`;
}

export function service(env = process.env) {
  return env.HEARTBEAT_PROJECT_SLUG || env.OPSCENTER_APP_NAME || 'node';
}

export function component(env = process.env) {
  return env.OPSCENTER_APP_NAME || 'app';
}

// B-64: OpsCenter exports OPS_CENTER_ENVIRONMENT (test | live) and, for a
// linked test/live pair, OPS_CENTER_ENV_PAIR (the live project's slug).
// Unset or empty means the field is left out.
export function environment(env = process.env) {
  return (env.OPS_CENTER_ENVIRONMENT || '').trim() || undefined;
}

export function envPair(env = process.env) {
  return (env.OPS_CENTER_ENV_PAIR || '').trim() || undefined;
}

/** The deploy key: ARTIFACT_HASH cut to 12, else the VM name's `-<12 hex>` suffix. */
export function artifactHash(env = process.env, hostname = osHostname()) {
  if (env.ARTIFACT_HASH) return env.ARTIFACT_HASH.slice(0, 12);
  const m = /-([0-9a-f]{12})$/.exec(hostname || '');
  return m ? m[1] : undefined;
}

export function level(severity) {
  const s = String(severity ?? '').toLowerCase();
  const name = ALIASES[s] || s;
  return LEVELS.includes(name) ? name : 'info';
}

export function idleBeatMs(env = process.env) {
  const v = env.OPSCENTER_LOG_IDLE_BEAT_MS;
  if (v === undefined || v === '') return DEFAULT_IDLE_BEAT_MS;
  return /^\d+$/.test(v) ? Number(v) : 0;
}

export function buildEntry({ message, severity, component: comp, date = new Date(), env = process.env, hostname = osHostname() }) {
  const entry = {
    _msg: String(message),
    _time: date.toISOString(),
    level: level(severity),
    service: service(env),
    host: hostname || undefined,
    source: 'app',
    component: comp || component(env),
    artifact_hash: artifactHash(env, hostname),
    environment: environment(env),
    env_pair: envPair(env),
  };
  for (const k of Object.keys(entry)) if (entry[k] === undefined || entry[k] === '') delete entry[k];
  return entry;
}

/**
 * Buffers entries and POSTs them at `maxBatch` lines or every `flushMs`.
 * Never throws; the timer never keeps the process alive.
 */
export function createShipper({
  env = process.env,
  transport = fetchTransport,
  hostname = osHostname(),
  maxBatch = MAX_BATCH,
  flushMs = FLUSH_MS,
  timeoutMs = TIMEOUT_MS,
  idleBeatMs: beatMs = idleBeatMs(env),
  fallback = null,
} = {}) {
  const url = ingestUrl(env);
  let buffer = [];
  let lastShipped = Date.now();
  const inflight = new Set();

  function post(entries) {
    if (entries.length === 0 || url === null) return Promise.resolve();
    lastShipped = Date.now();
    const body = entries.map((e) => JSON.stringify(e)).join('\n');
    const p = (async () => {
      let delivered = false;
      try {
        const res = await transport(url, { 'content-type': 'application/stream+json' }, body, { timeoutMs });
        delivered = res && res.status >= 200 && res.status < 300;
      } catch {
        delivered = false;
      }
      if (!delivered && fallback) {
        for (const e of entries) {
          try {
            fallback.send(e._msg, SYSLOG_SEVERITY[e.level] || e.level);
          } catch {
            // best effort
          }
        }
      }
    })();
    inflight.add(p);
    p.finally(() => inflight.delete(p));
    return p;
  }

  function flushNow() {
    const entries = buffer;
    buffer = [];
    return post(entries);
  }

  const timer = setInterval(() => {
    if (buffer.length > 0) {
      void flushNow();
    } else if (beatMs > 0 && Date.now() - lastShipped >= beatMs) {
      void post([{ ...buildEntry({ message: IDLE_MESSAGE, severity: 'info', env, hostname }), component: 'log_shipper' }]);
    }
  }, flushMs);
  timer.unref();

  return {
    kind: 'victorialogs',
    send(message, severity = 'info', extra = {}) {
      try {
        buffer.push(buildEntry({ message, severity, component: extra.component, env, hostname }));
        if (buffer.length >= maxBatch) void flushNow();
      } catch {
        // logging never breaks the caller
      }
    },
    async flush() {
      flushNow();
      await Promise.allSettled([...inflight]);
    },
    async close() {
      clearInterval(timer);
      flushNow();
      await Promise.allSettled([...inflight]);
      fallback?.close?.();
    },
  };
}

/**
 * The app's logger: JSON to VictoriaLogs when VICTORIALOGS_URL is usable
 * (syslog as the fallback for failed POSTs), UDP syslog otherwise. Both have
 * send(message, severity[, {component}]) and close().
 */
export function createLogger({ env = process.env, transport, hostname } = {}) {
  const syslog = createSyslog({ env });
  if (ingestUrl(env) === null) {
    return {
      kind: 'syslog',
      send: (message, severity = 'info') => syslog.send(message, severity),
      flush: async () => {},
      close: () => syslog.close(),
    };
  }
  const opts = { env, fallback: syslog };
  if (transport) opts.transport = transport;
  if (hostname) opts.hostname = hostname;
  return createShipper(opts);
}
