// Cron check-ins (OpsCenter cron kind C): an app that schedules its own jobs
// reports each run to POST <base>/crons/<name>/checkin with
// {status: start|success|fail, duration_ms?, error?}.
//
// Endpoint: CRON_CHECKIN_ENDPOINT (a base ending in /crons), else derived from
// HEARTBEAT_ENDPOINT (/heartbeat -> /crons). Token: HEARTBEAT_TOKEN (the
// runtime capability grant). Never throws and never fails the job: a missing
// endpoint/token, a transport error or a non-2xx answer is `false`.
//
// Only the status, a duration and an error *class* name are sent, never an
// error message or job output: those can hold personal data.
import { fetchTransport } from './transport.js';

const STATUSES = new Set(['start', 'success', 'fail']);
const CLASS = /^[A-Za-z0-9_.:-]{1,64}$/;

export function checkinUrl(name, env = process.env) {
  let base = env.CRON_CHECKIN_ENDPOINT || null;
  if (!base) {
    const hb = env.HEARTBEAT_ENDPOINT;
    if (!hb || !hb.endsWith('/heartbeat')) return null;
    base = hb.slice(0, -'/heartbeat'.length) + '/crons';
  }
  return `${base.replace(/\/+$/, '')}/${encodeURIComponent(name)}/checkin`;
}

export function errorClass(error) {
  const name = typeof error === 'string' ? error : error && (error.constructor?.name || error.name);
  return typeof name === 'string' && CLASS.test(name) ? name : undefined;
}

export async function checkin(name, status, { durationMs, error, env = process.env, transport = fetchTransport } = {}) {
  const url = checkinUrl(name, env);
  const token = env.HEARTBEAT_TOKEN;
  if (!url || !token || !STATUSES.has(status)) return false;

  const body = { status };
  if (Number.isInteger(durationMs) && durationMs >= 0) body.duration_ms = durationMs;
  const cls = errorClass(error);
  if (cls) body.error = cls;

  try {
    const { status: code } = await transport(
      url,
      { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
      JSON.stringify(body)
    );
    return code >= 200 && code < 300;
  } catch {
    return false;
  }
}

// Runs `job` between a start and a success/fail check-in and returns its
// result. The job's own exception is rethrown after the fail check-in.
// What a caught value may send: only an object's class (constructor name, or
// its name). A thrown string, number or null can be anything, an id or a
// person's name, so it sends no class at all.
export function thrownClass(thrown) {
  return thrown !== null && typeof thrown === 'object' ? errorClass(thrown) : undefined;
}

export async function withCheckin(name, job, opts = {}) {
  await checkin(name, 'start', opts);
  const started = Date.now();
  try {
    const result = await job();
    await checkin(name, 'success', { ...opts, durationMs: Date.now() - started });
    return result;
  } catch (e) {
    await checkin(name, 'fail', { ...opts, durationMs: Date.now() - started, error: thrownClass(e) });
    throw e;
  }
}
