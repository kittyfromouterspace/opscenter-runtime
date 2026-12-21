# Plan: the quality gate for PHP and Node repos

## Why

The quality gate (docs/quality-gate.md) is the fitness function of every
Elixir repo: one command, per-step logs, an allowlist ratchet, a self-audit,
a machine-readable `gate-report.json` and the `ops-center/quality-gate`
commit status. Laravel and Next.js apps that run on OpsCenter had none of
that — at best a CI workflow whose verdict lives only on GitHub.

## Decision: one runner, two presets

The runner ships in the Node package (`opscenter-runtime/quality`, CLI
`opscenter-quality`), zero dependencies like the rest of the package. PHP
apps use it too: a Laravel app already needs Node for its asset build, and a
second runner in PHP would drift from this one. What is stack-specific lives
in presets:

- `presets/laravel.js` — compile = `php -l` over tracked PHP + `composer
  validate`; format = Pint (`--test` in the gate, applied by `fix`);
  lockfile = `composer install --dry-run`; `dd`/`dump`/`var_dump`/`ray`
  ratchet; tests = Pest/PHPUnit JUnit with a file-level ratchet;
  `composer audit`; PHPStan when the repo has `phpstan.neon`.
- `presets/nextjs.js` — compile = codegen + `tsc --noEmit` (the repo may pass
  its own baseline-gated typecheck); lint; Prettier when configured;
  `npm ls` drift; knip when installed; `console.log`/`debugger` ratchet;
  tests; `npm audit --omit=dev`.

Shared, identical to the Elixir steps: `secret_scan` (gitleaks over the
tracked tree, missing binary/config is an error), `confidentiality` (same
rules, allowlist file and denylist variables; `denylist: false` for a
private app repo whose organisation names are expected in it),
`fleet_conformance` (`.opscenter/repo.json` schema 1), `license_check`.

## Contract kept from the Elixir runner

- only the compile phase blocks; every other failure is reported and the run
  continues; steps of a phase run in parallel; fix mode is sequential;
- logs in `${TMPDIR:-/tmp}/quality-gate/<dir>-<hash>/`, `latest-<step>.log`,
  stale symlinks removed for skipped steps;
- `gate-report.json` schema 1 with the same keys;
- `attest` refuses dirty trees, stale SHAs and unpushed commits;
- the Auditor row: missing steps, verdict mismatch, errors without output,
  silent strict steps;
- `.tool-versions` pins (`nodejs`, `php`) are asserted.

Difference: the log-dir hash is sha256-based (the Erlang `phash2` is not
reproducible outside the VM), so an Elixir and a Node gate on the same
checkout use different dirs. They never run on the same checkout.

## Tests

`test/quality-*.test.js`: runner semantics, report and attestation (with an
injected command runner), every shared step against throwaway git repos,
gitleaks against a runtime-generated token, the JUnit ratchet, presets.
The php-lint test needs `php` + `composer` and skips without them.
