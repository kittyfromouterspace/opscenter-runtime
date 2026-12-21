// Metrics push — wire schema v1, identical to the Elixir
// OpsCenter.Runtime.Metrics contract: {v:1, collected_at, metrics:[{name,
// kind,value,labels?,unit?,scope?}]}. Endpoint: METRICS_ENDPOINT, else derived
// from HEARTBEAT_ENDPOINT (/heartbeat → /metrics). Token:
// OPS_CENTER_METRICS_TOKEN or HEARTBEAT_TOKEN. Unset → no-op.
import * as runtime from './runtime.js';
import { fetchTransport } from './transport.js';

const isNumeric = (v) => (typeof v === 'number' && Number.isFinite(v)) || (typeof v === 'string' && v.trim() !== '' && Number.isFinite(Number(v)));

export function normalize(rows) {
  const out = [];
  for (const row of rows) {
    if (!row || typeof row !== 'object') continue;
    const { name, kind, value } = row;
    if (typeof name !== 'string' || name === '' || typeof kind !== 'string' || !isNumeric(value)) continue;
    const metric = { name, kind, value: Number(value) };
    if (row.labels && typeof row.labels === 'object') {
      metric.labels = Object.fromEntries(Object.entries(row.labels).map(([k, v]) => [k, String(v)]));
    }
    if (typeof row.unit === 'string') metric.unit = row.unit;
    if (typeof row.scope === 'string') metric.scope = row.scope;
    out.push(metric);
  }
  return out;
}

export function payload(rows) {
  return { v: 1, collected_at: new Date().toISOString(), metrics: normalize(rows) };
}

export function endpoint(env = process.env) {
  if (env.METRICS_ENDPOINT) return env.METRICS_ENDPOINT;
  const hb = env.HEARTBEAT_ENDPOINT;
  return hb && hb.endsWith('/heartbeat') ? hb.slice(0, -'/heartbeat'.length) + '/metrics' : null;
}

export async function pushOnce({ env = process.env, transport = fetchTransport } = {}) {
  const url = endpoint(env);
  const token = env.OPS_CENTER_METRICS_TOKEN || env.HEARTBEAT_TOKEN;
  if (!url || !token) return false;
  try {
    const { status } = await transport(
      url,
      { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
      JSON.stringify(payload(runtime.collectMetrics()))
    );
    return status >= 200 && status < 300;
  } catch {
    return false;
  }
}
