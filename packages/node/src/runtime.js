// Probe registry: the app registers framework-specific probes once;
// heartbeat and metrics read them fail-soft (a throw or a wrong type
// degrades to "unknown", never breaks the beat).
let migrationsPending = null;
let drainSafe = null;
let draining = null;
let liveness = null;
let collectors = [];

export const registerMigrationsPending = (fn) => void (migrationsPending = fn);
export const registerDrainSafe = (fn) => void (drainSafe = fn);
export const registerDraining = (fn) => void (draining = fn);
export const registerLiveness = (fn) => void (liveness = fn);
export const registerCollector = (fn) => void collectors.push(fn);

function probe(fn, type) {
  if (!fn) return null;
  try {
    const v = fn();
    if (type === 'int') return Number.isInteger(v) ? v : null;
    return typeof v === 'boolean' ? v : null;
  } catch {
    return null;
  }
}

export const getMigrationsPending = () => probe(migrationsPending, 'int');
export const isDraining = () => probe(draining, 'bool') ?? false;
export const getDrainSafe = () => probe(drainSafe, 'bool');

export function livenessExtra() {
  if (!liveness) return {};
  try {
    const out = liveness();
    return out && typeof out === 'object' && !Array.isArray(out) ? out : {};
  } catch {
    return {};
  }
}

export function collectMetrics() {
  const mem = process.memoryUsage();
  let rows = [
    { name: 'node_memory_rss_bytes', kind: 'gauge', value: mem.rss, unit: 'bytes' },
    { name: 'node_heap_used_bytes', kind: 'gauge', value: mem.heapUsed, unit: 'bytes' },
  ];
  for (const fn of collectors) {
    try {
      const out = fn();
      if (Array.isArray(out)) rows = rows.concat(out);
    } catch {
      // a broken collector never blocks the others
    }
  }
  return rows;
}

export function reset() {
  migrationsPending = drainSafe = draining = liveness = null;
  collectors = [];
}
