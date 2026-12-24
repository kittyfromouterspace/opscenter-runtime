# B-42 follow-up: check-in review fixes

Two LOW findings from the post-merge review of the check-in helpers (#11).

1. **Node `withCronCheckin` sent a thrown string as the error class.** `throw 'user_4711'` would leave the process (GDPR). Fix: only a thrown object sends a class (its constructor name, as before); strings, numbers and `null` send none. Explicit `cronCheckin(name, 'fail', { error: 'TimeoutError' })` keeps working: the caller chose that class.
2. **PHP `hooks()` kept one `startedAt` per instance.** Two scheduler events wired to one `CronCheckin` that overlap swapped their start times. Fix: start times keyed by event name and cleared when the event finishes.

Plus a README line in each language: the start ping can delay a job by at most 10 s (the request timeout) when OpsCenter does not answer.

Python needs no code change: `with_checkin` only sees exception objects, so it always sends a class name.

Test-first: a Node test that thrown strings, numbers and `null` never leave the process (plus a guard for a thrown plain object), and a PHP test with two overlapping events on one instance. Mutation check per fix.
