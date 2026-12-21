// One heartbeat POST — parity with the Elixir HeartbeatSender and the PHP
// Heartbeat: project_slug/server_name/vm_name/placement_name/health always;
// migrations_pending when a probe is registered; draining always, drain_safe
// only while draining; liveness extras last. observed_version/config_hash are
// not sent (the host pump owns them). Unset endpoint/token → no-op false.
import { hostname } from 'node:os';
import * as runtime from './runtime.js';
import { fetchTransport } from './transport.js';

export function buildPayload(env = process.env) {
  const isDraining = runtime.isDraining();
  const payload = {
    project_slug: env.HEARTBEAT_PROJECT_SLUG || null,
    server_name: env.SERVER_NAME || hostname(),
    vm_name: env.VM_NAME || hostname(),
    placement_name: env.PLACEMENT_NAME || 'default',
    health: 'ok',
    draining: isDraining,
  };
  const pending = runtime.getMigrationsPending();
  if (pending !== null) payload.migrations_pending = pending;
  if (isDraining) payload.drain_safe = runtime.getDrainSafe() ?? false;
  return { ...payload, ...runtime.livenessExtra() };
}

export async function sendOnce({ env = process.env, transport = fetchTransport } = {}) {
  const endpoint = env.HEARTBEAT_ENDPOINT;
  const token = env.HEARTBEAT_TOKEN;
  if (!endpoint || !token) return false;
  try {
    const { status } = await transport(
      endpoint,
      { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
      JSON.stringify(buildPayload(env))
    );
    return status >= 200 && status < 300;
  } catch {
    return false;
  }
}
