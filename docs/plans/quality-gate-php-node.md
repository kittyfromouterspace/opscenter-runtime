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

The log dir must be the one the OpsCenter agent harness computes
(`OpsCenter.Runtime.QualityGate.default_log_dir/1`: `:erlang.phash2` of the
absolute path). `phash2` can't be reproduced outside the VM, so the runner
takes `QUALITY_GATE_LOG_DIR` first, else asks `erl` for the exact hash, else
falls back to a sha1 dir and warns that the harness won't find the report.

## Learnings folded in from the first Laravel gate in production use

A standalone bash gate written for a Laravel app ran green on a 3,000-test
suite before this runner was ready. What it learned is now in the runner and
the laravel preset, so apps keep only a thin `scripts/quality.sh`:

- harness-exact log dir (above), and the `test` summary always carries an
  ExUnit-style count, because the harness holds merges on a falling count;
- the test environment never depends on a developer's `.env`: throwaway
  `APP_KEY`, sqlite in memory, `public/hot` when there is no Vite manifest,
  throwaway Passport keys; what the run creates it removes;
- `composer audit` against a baseline file: an app with years of known
  advisories still sees every new one as an error;
- `deps` (composer install) runs first and blocks: format and tests need
  `vendor/`;
- `shell_syntax` for `bin/*` and `scripts/*.sh`;
- a history secret scan is opt-in (`secretHistory`); in a linked worktree a
  scan that saw 0 commits is a failure, not a pass;
- a gate run deletes the old report before any step, so a crash can't leave
  a stale verdict; subsets (`precommit`, `prepush`) never write one.

## Tests

`test/quality-*.test.js`: runner semantics, report and attestation (with an
injected command runner), every shared step against throwaway git repos,
gitleaks against a runtime-generated token, the JUnit ratchet, presets.
The php-lint test needs `php` + `composer` and skips without them.
