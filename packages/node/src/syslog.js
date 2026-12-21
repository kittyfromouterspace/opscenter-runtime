// Application logs → UDP syslog to the host's rsyslog → VictoriaLogs. Same
// rules as the Elixir SyslogLogger and the PHP Syslog:
//   host      SYSLOG_HOST, else the default route gateway, else 127.0.0.1
//   port      SYSLOG_PORT, else 514
//   app name  OPSCENTER_APP_NAME, else HEARTBEAT_PROJECT_SLUG, else "node"
//   format    RFC 3164, facility local0, one datagram per line, fire and forget
// The guest VM runs no syslog daemon.
import dgram from 'node:dgram';
import { readFileSync } from 'node:fs';
import { hostname as osHostname } from 'node:os';

export const DEFAULT_PORT = 514;
/** rsyslog's default maximum message size. */
export const MAX_BYTES = 8000;
const LOCAL0 = 16;
const SEVERITY = { emerg: 0, alert: 1, crit: 2, err: 3, error: 3, warning: 4, warn: 4, notice: 5, info: 6, debug: 7 };
const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

export function gatewayFromRouteTable(table) {
  for (const line of String(table).split(/\r?\n/)) {
    const cols = line.trim().split(/\s+/);
    if (cols.length < 3 || cols[1] !== '00000000' || !/^[0-9A-Fa-f]{8}$/.test(cols[2])) continue;
    const ip = cols[2].match(/../g).reverse().map((h) => parseInt(h, 16)).join('.');
    if (ip !== '0.0.0.0') return ip;
  }
  return null;
}

export function host({ env = process.env, routeTable = '/proc/net/route' } = {}) {
  if (env.SYSLOG_HOST) return env.SYSLOG_HOST;
  try {
    return gatewayFromRouteTable(readFileSync(routeTable, 'utf8')) ?? '127.0.0.1';
  } catch {
    return '127.0.0.1';
  }
}

export function port(env = process.env) {
  return /^\d+$/.test(env.SYSLOG_PORT || '') ? Number(env.SYSLOG_PORT) : DEFAULT_PORT;
}

export function appName(env = process.env) {
  return env.OPSCENTER_APP_NAME || env.HEARTBEAT_PROJECT_SLUG || 'node';
}

function truncate(line) {
  const buf = Buffer.from(line);
  if (buf.length <= MAX_BYTES) return line;
  // Cut on a byte budget, dropping a partial trailing UTF-8 sequence.
  return buf.subarray(0, MAX_BYTES).toString('utf8').replace(/\uFFFD$/, '');
}

export function formatLine({ severity = 'info', message, appName: app, hostname, pid, date = new Date() }) {
  const pri = LOCAL0 * 8 + (SEVERITY[severity] ?? SEVERITY.info);
  const pad = (n) => String(n).padStart(2, '0');
  const stamp = `${MONTHS[date.getMonth()]} ${String(date.getDate()).padStart(2, ' ')} ${pad(date.getHours())}:${pad(date.getMinutes())}:${pad(date.getSeconds())}`;
  return truncate(`<${pri}>${stamp} ${hostname} ${app}[${pid}]: ${message}`);
}

export function createSyslog({ env = process.env, host: h = host({ env }), port: p = port(env), appName: app = appName(env), pid = process.pid } = {}) {
  const socket = dgram.createSocket(h.includes(':') ? 'udp6' : 'udp4');
  socket.on('error', () => {}); // fire and forget
  socket.unref();
  const name = osHostname();
  return {
    send(message, severity = 'info') {
      const line = formatLine({ severity, message, appName: app, hostname: name, pid });
      socket.send(line, p, h);
    },
    close() {
      try {
        socket.close();
      } catch {
        // already closed
      }
    },
  };
}
