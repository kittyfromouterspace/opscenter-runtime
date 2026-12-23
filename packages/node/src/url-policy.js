// Where may a bearer credential be sent? Same rule as the Elixir
// OpsCenter.Runtime.HTTP, the PHP UrlPolicy and the Python transport:
//   - https: always (fetch verifies the certificate);
//   - http: only to loopback, private-range IP literals (RFC 1918,
//     fc00::/7, link-local) or hosts listed in OPSCENTER_PLAIN_HTTP_HOSTS.
import { isIPv4, isIPv6 } from 'node:net';

function allowlist(env) {
  return String(env.OPSCENTER_PLAIN_HTTP_HOSTS || '')
    .split(',')
    .map((h) => h.trim())
    .filter(Boolean);
}

function privateV4(ip) {
  const [a, b] = ip.split('.').map(Number);
  return a === 127 || a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168) || (a === 169 && b === 254);
}

function privateV6(ip) {
  const lower = ip.toLowerCase();
  if (lower === '::1') return true;
  const first = parseInt(lower.split(':')[0] || '0', 16);
  return (first & 0xfe00) === 0xfc00 || (first & 0xffc0) === 0xfe80;
}

export function allowed(url, env = process.env) {
  let parsed;
  try {
    parsed = new URL(url);
  } catch {
    return false;
  }
  const scheme = parsed.protocol.replace(':', '').toLowerCase();
  const host = parsed.hostname.replace(/^\[|\]$/g, '');
  if (!host) return false;
  if (scheme === 'https') return true;
  if (scheme !== 'http') return false;
  if (host === 'localhost' || allowlist(env).includes(host)) return true;
  if (isIPv4(host)) return privateV4(host);
  if (isIPv6(host)) return privateV6(host);
  return false;
}

export function assertAllowed(url, env = process.env) {
  if (!allowed(url, env)) {
    throw new Error(`refusing to send credentials to ${url}: use https, or list the host in OPSCENTER_PLAIN_HTTP_HOSTS`);
  }
}
