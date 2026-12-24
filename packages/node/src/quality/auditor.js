// The Discharge Nurse: audits the gate's own run (port of the Elixir
// QualityGate.Auditor). Findings: missing_step (planned, no row),
// verdict_mismatch (aggregate disagrees with the rows), unhandled_error (an
// error row with no output), silent_step (an ok row with no output from a step
// declared audit: 'strict').
export const ROW = 'auditor';

export function audit(planned, results, reportedStatus) {
  const findings = [];
  for (const step of planned) {
    if (!(step.name in results)) findings.push({ severity: 'error', step: step.name, kind: 'missing_step', detail: 'planned step produced no result row — it never ran' });
  }
  const derived = Object.values(results).some((r) => r.status === 'error') ? 'failed' : 'ok';
  if (reportedStatus && reportedStatus !== derived) {
    findings.push({ severity: 'error', step: ROW, kind: 'verdict_mismatch', detail: `gate reported ${reportedStatus}, its rows say ${derived}` });
  }
  for (const [name, r] of Object.entries(results)) {
    if (r.status === 'error' && !String(r.output ?? '').trim()) findings.push({ severity: 'error', step: name, kind: 'unhandled_error', detail: 'failed without output — undebuggable from the log' });
  }
  for (const step of planned) {
    const r = results[step.name];
    if (step.audit === 'strict' && r?.status === 'ok' && !String(r.output ?? '').trim()) {
      findings.push({ severity: 'error', step: step.name, kind: 'silent_step', detail: 'reported success with no evidence it checked anything' });
    }
  }
  return findings;
}
