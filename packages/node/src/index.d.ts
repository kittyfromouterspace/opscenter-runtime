export type Env = Record<string, string | undefined>;
export type Transport = (url: string, headers: Record<string, string>, body: string) => Promise<{ status: number; body: string }>;
export type Bundle = Record<string, string | number | boolean>;

export function allowed(url: string, env?: Env): boolean;
export function assertAllowed(url: string, env?: Env): void;

export const BOOTSTRAPPED_ENV: 'OPSCENTER_RUNTIME_BOOTSTRAPPED';
export const DEFAULT_RETRY_DELAYS: readonly number[];
export interface BootstrapOptions {
  transport?: Transport;
  env?: Env;
  tokenPath?: string;
  endpointPath?: string;
  fallbackPath?: string;
  retry?: number[];
  sleep?: (seconds: number) => Promise<unknown>;
}
export class Bootstrap {
  constructor(options?: BootstrapOptions);
  /** The applied bundle, {} when a parent already applied it, null when inactive. Throws to fail closed. */
  apply(): Promise<Bundle | Record<string, never> | null>;
}
/** Idempotent per process. */
export function bootstrap(options?: BootstrapOptions): Promise<Bundle | Record<string, never> | null>;
export function resetRun(): void;

export interface MetricRow {
  name: string;
  kind: 'gauge' | 'counter' | string;
  value: number | string;
  labels?: Record<string, unknown>;
  unit?: string;
  scope?: string;
}
export namespace runtime {
  function registerMigrationsPending(fn: () => number | null): void;
  function registerDrainSafe(fn: () => boolean): void;
  function registerDraining(fn: () => boolean): void;
  function registerLiveness(fn: () => Record<string, unknown>): void;
  function registerCollector(fn: () => MetricRow[]): void;
  function getMigrationsPending(): number | null;
  function isDraining(): boolean;
  function getDrainSafe(): boolean | null;
  function livenessExtra(): Record<string, unknown>;
  function collectMetrics(): MetricRow[];
  function reset(): void;
}

export function heartbeatPayload(env?: Env): Record<string, unknown>;
export function sendHeartbeat(options?: { env?: Env; transport?: Transport }): Promise<boolean>;

export function normalizeMetrics(rows: unknown[]): MetricRow[];
export function metricsPayload(rows: unknown[]): { v: 1; collected_at: string; metrics: MetricRow[] };
export function metricsEndpoint(env?: Env): string | null;
export function pushMetrics(options?: { env?: Env; transport?: Transport }): Promise<boolean>;

export function health(env?: Env): { status: 200; body: { status: 'ok'; project: string | null; server: string } };

export type Severity = 'emerg' | 'alert' | 'crit' | 'err' | 'error' | 'warning' | 'warn' | 'notice' | 'info' | 'debug';
export function createSyslog(options?: { env?: Env; host?: string; port?: number; appName?: string; pid?: number }): {
  send(message: string, severity?: Severity): void;
  close(): void;
};
export function syslogLine(o: { severity?: Severity; message: string; appName: string; hostname: string; pid: number; date?: Date }): string;
export function syslogHost(o?: { env?: Env; routeTable?: string }): string;
export function syslogPort(env?: Env): number;
export function syslogAppName(env?: Env): string;
export const fetchTransport: Transport;

/** B-62: one JSON log line for VictoriaLogs (the Elixir B-313 fields). */
export interface LogEntry {
  _msg: string; _time: string; level: string; service: string; host?: string;
  source: 'app'; component: string; artifact_hash?: string;
  /** B-64: from OPS_CENTER_ENVIRONMENT / OPS_CENTER_ENV_PAIR, when set. */
  environment?: string; env_pair?: string;
}
export interface Logger {
  kind: 'victorialogs' | 'syslog';
  send(message: string, severity?: Severity | 'critical' | 'emergency', extra?: { component?: string }): void;
  flush(): Promise<void>;
  close(): Promise<void> | void;
}
/** JSON to $VICTORIALOGS_URL/insert/jsonline when set (syslog fallback), UDP syslog otherwise. Never throws. */
export function createLogger(options?: { env?: Env; transport?: Transport; hostname?: string }): Logger;
export function createLogShipper(options?: {
  env?: Env; transport?: Transport; hostname?: string; maxBatch?: number; flushMs?: number;
  timeoutMs?: number; idleBeatMs?: number; fallback?: { send(message: string, severity?: string): void; close?(): void } | null;
}): Logger;
export function logIngestUrl(env?: Env): string | null;
export function logEntry(o: { message: string; severity?: string; component?: string; date?: Date; env?: Env; hostname?: string }): LogEntry;

export type CronCheckinStatus = 'start' | 'success' | 'fail';
export interface CronCheckinOptions { durationMs?: number; error?: unknown; env?: Env; transport?: Transport }
/** Report one run of an app-scheduled job (OpsCenter cron kind C). Never throws. */
export function cronCheckin(name: string, status: CronCheckinStatus, options?: CronCheckinOptions): Promise<boolean>;
/** Run `job` between start and success/fail check-ins; rethrows the job's error. */
export function withCronCheckin<T>(name: string, job: () => T | Promise<T>, options?: Omit<CronCheckinOptions, 'durationMs' | 'error'>): Promise<T>;
export function cronCheckinUrl(name: string, env?: Env): string | null;

// B-26: TEST banner, tab title and mail subject from OPS_CENTER_STAGE.
export function stageIsTest(env?: Env): boolean;
export function stageBannerText(env?: Env): string;
export function stageBannerHtml(env?: Env): string;
export function stageBannerProps(env?: Env): { id: string; role: string; style: Record<string, string>; children: string } | null;
export function stageInject(html: string, env?: Env): string;
export function stageSubject(text: string, env?: Env): string;
export function stageTitle(title: string, env?: Env): string;
export function stageMailPlugin(mail: { data?: { subject?: unknown } }, callback: (err?: Error) => void): void;
