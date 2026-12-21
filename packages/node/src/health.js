// Framework-agnostic liveness response. Deliberately DB-free: liveness is not
// readiness (a DB blip must not flap the health gate during migrate-once).
import { hostname } from 'node:os';

export function handle(env = process.env) {
  return {
    status: 200,
    body: { status: 'ok', project: env.HEARTBEAT_PROJECT_SLUG || null, server: env.SERVER_NAME || hostname() },
  };
}
