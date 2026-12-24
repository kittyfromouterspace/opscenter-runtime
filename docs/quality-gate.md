# The quality gate

The quality gate is each repo's fitness function. It is designed to be the
merge guard on its own — run it locally before pushing, whether or not CI
also runs it:

```bash
scripts/quality.sh gate
```

The runner machinery (phases, parallelism, logging, toolchain assertion,
allowlist ratchet, run auditing) lives here in
`OpsCenter.Runtime.QualityGate`. Each repo owns its **steps** — which checks
exist and how they run — in `lib/<repo>/steps/`, plus a thin
`scripts/quality.sh` wrapper. Every gate step is also a standalone command
(`scripts/quality.sh format`), so a red step is re-runnable in isolation.

## The rules that make a gate trustworthy

1. **A failing gate means do not push.** No `--no-verify`, no "CI will
   catch it". There is no other net.
2. **Only `compile` blocks.** A red build makes every other step report
   noise, so it halts the run; every other failure is reported and the
   remaining steps still run, so one red step never hides another.
3. **Per-step logs.** Every step writes a timestamped log plus a
   `latest-<step>.log` symlink to the checkout's own log dir,
   `${TMPDIR:-/tmp}/quality-gate/<repo dir>-<path hash>/`
   (`OpsCenter.Runtime.QualityGate.default_log_dir/1`). The report ends with
   a `logs:` line naming it — read the log there, never re-run a step to
   see its output again. Repos and worktrees never share a log dir, so
   parallel agents can't read each other's results. Skipped steps get
   their stale symlink removed so a leftover log can never masquerade as
   this run's result.
4. **Known debt is allowlisted, new debt fails.** The allowlist ratchet
   (`config/quality_allowlist.txt`) is how a repo with history keeps a
   red-to-green gate without a flag day. Re-seed only deliberately, after
   a cleanup, never to silence the gate.
5. **The gate audits itself.** The Auditor (Discharge Nurse) fails the
   run when a step reports success with no evidence, a failure with no
   output, or a planned step produced no row.

## The verdict leaves the terminal: report + attestation

A gate result nobody else can see is a claim, not evidence. Two
artefacts make it evidence (`OpsCenter.Runtime.QualityGate.Report`, B-2006):

- **`gate-report.json`** in the log dir after every `gate` run: schema
  version, repo, HEAD SHA, whether the tree was dirty, toolchain, overall
  status, and per step `{name, status, duration_ms, log, summary}`.
  Agents read this, never the text report or the raw logs.
- **The `ops-center/quality-gate` commit status** on the report's SHA, posted
  through `gh api` by `scripts/quality.sh attest` (and tried
  automatically at the end of `gate`). It is refused for a dirty tree, a
  SHA that is not HEAD, or a commit not yet on a remote — the usual flow
  is `gate` → commit → push → `attest`. Automation (a merge bot, a coding
  agent) can read this status as "the repo's own gate passed on exactly
  this commit".

## Fix mode

`scripts/quality.sh fix` runs the repo's **fixable steps** — the checks
whose repairs are safe and mechanical — and reports the working-tree paths
they touched:

- `format` — applies `mix format` (Styler as a plugin). The gate's format
  step already rewrites rather than fails; fix mode makes the intent
  explicit.
- repo-specific rebuilders — e.g. regenerating a derived artefact that is
  too slow for the gate; the gate step checks freshness and points here.

The contract (see `OpsCenter.Runtime.QualityGate.Step`):

- `run/1` stays side-effect-free; `fix/1` is the optional callback that
  may mutate the tree. Fixes run **sequentially** — two concurrent
  rewriters are a race.
- A fix must be mechanical. If repairing needs judgment (a migration
  name, which advisory to accept), the step fails with instructions
  instead of guessing.
- Fixes are not verification: after `fix`, commit the changes and re-run
  `gate`.

We deliberately do **not** use git hooks for any of this. Hooks are
invisible, per-clone (`core.hooksPath` must be set by hand), fire on the
wrong granularity (every commit, not every push-readiness check), and
bypass the gate's logging and audit. Anything a hook used to do belongs
in a step: verification in `gate`, repair in `fix`.

## The shared steps (`OpsCenter.Runtime.QualityGate.Best`)

`Best` is the common denominator: steps that apply mechanically to every
repo shape. Compose with `Best.phases/1`, or pick lists with
`Best.dev_checks/1` / `Best.security/2`; keep repo-specific steps local.

| Step | Phase | Applies to | Why |
|---|---|---|---|
| `compile` (warnings-as-errors, alone, blocking) | compile | everything | Nothing meaningful runs on a red build. |
| `fleet_conformance` | dev_checks | repos with `.opscenter/repo.json` | Manifest conventions; see [repo-manifest.md](repo-manifest.md). |
| `format` (apply + report, never red for style) | dev_checks | everything | Mechanical rewrites aren't worth a red gate; syntax errors still fail. |
| `unused_deps` | dev_checks | everything | Lockfile drift hides the real graph. |
| `no_debug_output` | dev_checks | everything | `IO.inspect`/`dbg` in prod code is unfinished work; allowlist ratchet. |
| `no_unsafe_atoms` | dev_checks | everything | `String.to_atom/1` on dynamic input is a one-request DoS. |
| `secret_scan` (gitleaks, tracked tree) | dev_checks | everything with `.gitleaks.toml` | A scan that silently doesn't run reads like a clean one, so a missing binary/config is an error, never a skip. |
| `confidentiality` | dev_checks | everything | Deployment-specific names, hosts, IPs and agent notes; see below. |
| `license_check` | dev_checks | public repos | No LICENSE = legally unusable by anyone else. |
| `test` (alone) | test | everything | Needs the build; never shares a phase with heavy analysers. |
| `deps_audit` (`mix deps.audit`) | security | deps with `mix_audit` | Known-advisory pin drift is invisible otherwise. |
| `sobelow` | security | Phoenix apps only | Web-surface security lint. |
| `secret_scan_history` | **standalone only** | everything | Whole-history findings can't be fixed by the gated commit. Run before publishing and after rotating. |
| `coverage` | **standalone only** | repos with excoveralls | Informational; never gates. |

Steps that are valuable but repo-specific (generated-code drift checks,
migration staging, architecture layer rules, dialyzer, product contract
tests) stay in the repo: copy the *pattern* — script, allowlist ratchet,
gate step shelling out to it — not the rules.

## Confidentiality: keep deployment details out of published code

`OpsCenter.Runtime.QualityGate.Steps.Confidentiality` scans the tracked
tree for things that are not credentials but still must not ship in a
public repository.

Built-in rules (no configuration):

- tracked `.opencode/`, `.claude/`, `.serena/` (agent session notes)
- tracked `*.db`, `*.sqlite`, `*.sqlite3`
- `/home/<name>/` paths (generic container users such as `app` are fine)
- public IPv4 literals — private, loopback, link-local, documentation
  (192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24) and well-known public
  resolvers are fine

The **denylist** holds your organisation's own names, hostnames, IP ranges
and project names: one case-insensitive regex per line, `#` comments. It
is private by nature, so it never lives in the repository:

- locally: `export OPS_CENTER_DENYLIST_FILE=~/.config/ops-center/denylist.txt`
- in CI: store the list as a secret and expose it as `OPS_CENTER_DENYLIST`

Without a denylist the step warns locally and **fails when `CI` is set**,
so a public repo's CI can't pass by accident with only the built-in rules.
Findings print as `path:line: denylist pattern #N`; the matched text is
never echoed, because CI logs of a public repo are public too.

Intentional exceptions go in `config/confidentiality_allowlist.txt`
(committed):

```text
ip 104.16.0.0/13        # CDN range the edge trusts
path test/fixtures/**   # vendored fixtures
home builder            # /home/builder in a build image
```

## Adopting the gate in a repo

1. Depend on `ops_center_runtime` (git dep, pinned by ref). Add
   `mix_audit` (and `sobelow` for Phoenix) as dev deps and a
   `.gitleaks.toml` that extends the defaults.
2. Create `lib/<repo>/steps/*.ex` modules implementing
   `OpsCenter.Runtime.QualityGate.Step` (`run/1`; `fix/1` when the repair is
   mechanical).
3. Create `lib/<repo>/quality_gate.ex`: `phases/0`, `standalone_steps/0`,
   `fixable_steps/0`, `gate/1`/`fix/1` delegating to the shared runner,
   `help/0`. Profiles (a fast `precommit`, a slow `prepush`) are just
   alternative phase lists.
4. A thin `scripts/quality.sh`: `gate` (runs, prints the report, writes
   `gate-report.json`, tries `attest`), `fix`, `attest`,
   `update_allowlist`, and a catch-all that forwards to `run_step/2`.
5. Optionally write `.opscenter/repo.json` for `FleetConformance`
   (see [repo-manifest.md](repo-manifest.md)), and set up the
   confidentiality denylist (above).
6. Run `gate` green, then keep it red-to-green via the allowlist ratchet.

## PHP and Node repos

The same contract ships in the Node package as `opscenter-runtime/quality`
with the `opscenter-quality` CLI:

| command | does |
|---|---|
| `gate` | every step; writes `gate-report.json`; attests unless `QUALITY_NO_ATTEST=1` |
| `<profile>` | a named subset from the config's `profiles` (the laravel preset has `precommit` and `prepush`); writes no report |
| `<step>` | one step |
| `fix` | the fixable steps, one after the other |
| `attest` | posts the last report as `ops-center/quality-gate` |
| `list`, `help` | |

A repo describes its steps in `quality.config.mjs`, usually from a preset.
The default export is a config, or a function `({presets, steps}) => config`,
which works without importing the package by name:

```js
// quality.config.mjs — a Laravel app
export default ({ presets }) =>
  presets.laravel({
    repo: 'example_app',
    debugRoots: ['app', 'routes', 'config', 'resources'],
    auditBaseline: 'scripts/quality/composer-audit-baseline.txt',
    testEnv: { CASHIER_CURRENCY: 'eur' },
    assets: [['npm', 'ci', '--no-audit', '--no-fund'], ['npm', 'run', 'build']],
    assetsOptIn: 'QUALITY_FULL',
  });
```

```js
// quality.config.mjs — a Next.js app with its own baseline-gated typecheck
import { nextjs } from 'opscenter-runtime/quality/presets/nextjs';
export default nextjs({
  repo: 'example_app',
  compile: [['npm', 'run', 'db:generate'], ['bash', 'scripts/ci/typecheck-gate.sh']],
});
```

`scripts/quality.sh` stays: the OpsCenter agent harness looks for it and runs
`bash scripts/quality.sh gate` in the checkout. It is a thin wrapper that
calls the CLI with the app's config (`exec node <runtime>/bin/opscenter-quality.js "$@"`).

### What the harness reads

- **Log dir.** The harness looks for `gate-report.json` in
  `OpsCenter.Runtime.QualityGate.default_log_dir/1`:
  `<System.tmp_dir!>/quality-gate/<basename>-<hash>`, hash =
  `:erlang.phash2(abs_path, 0x100000000)` as 8 lowercase hex digits. The
  runner uses `QUALITY_GATE_LOG_DIR` when set; otherwise it asks `erl` for
  the exact hash. Without `erl` it falls back to a sha1 dir and warns that
  the harness won't find the report there. The harness hashes the
  checkout path as given, while Node resolves symlinks, so the runner
  hashes `$PWD` (unresolved) when it is the same directory as the working
  directory. The tmp root follows
  `System.tmp_dir!/0`: the first writable dir of `TMPDIR`, `TEMP`, `TMP`,
  `/tmp`.
- **Test count.** The `test` step's summary is always an ExUnit-style line
  built from the JUnit report, green or red:
  `3041 tests, 0 failures (17 skipped)`. Failures include errors. The
  harness reads it with ExUnit's summary pattern and holds a merge when
  the count drops. The commit status description carries it too. A green
  gate can report `N tests, M failures` with M > 0: those failures are all
  in test files the allowlist ratchet lists as known red.
- **No stale verdict.** `gate` removes the old `gate-report.json` before
  any step runs. A single step or a profile never writes one.
- **Statuses** are `ok`, `warning`, `skip` and `error` (the overall status
  is `ok` or `failed`); `cache` is `{}`.
- **Toolchain pins.** `.tool-versions` pins (`nodejs`, `php`, …) are
  compared with the running toolchain before any step. A different major
  or minor version fails the gate at once, with only a `toolchain` row. A
  patch-level difference is a `warning` row named `toolchain` whose summary
  names the pin and the version found, and every step still runs. A pin
  with fewer parts is a prefix (`8.4` takes any 8.4.x); non-numeric pins
  compare exactly.

### The laravel preset

| phase | steps |
|---|---|
| compile (blocking) | `deps` (composer install, skipped when `vendor/` is newer than the lock), `compile` (`php -l` over tracked PHP + `composer validate --strict`), optional `frontend_build` |
| dev_checks | `format` (Pint `--test`; an error unless `formatWarnOnly`; `QUALITY_FORMAT_BASE=<ref>` checks a diff), `lockfile`, `shell_syntax`, `no_debug_output`, `secret_scan`, `confidentiality`, `fleet_conformance`, `license_check` |
| test | `test`: Pest with JUnit in the log dir |
| security | `deps_audit` (composer audit against `auditBaseline`; npm production audit when there is a `package-lock.json`), `static_analysis` when `phpstan.neon` exists |

The test environment needs no `.env`. It sets `APP_ENV=testing`, a
throwaway `APP_KEY` (new on every run, never a real key), sqlite in memory,
array cache, session and mail, the sync queue, `log` broadcasting and the
`local` disk; `testEnv` adds the app's own keys over these
(`isolatedTestEnv: false` turns them off for a suite that needs a real
database).

A checkout's `.env` never reaches the suite either; on a laptop it may hold
real keys. With `APP_ENV` set in the real environment, Laravel loads
`.env.<APP_ENV>` instead of `.env` when that file exists, so the step writes
an empty, marked `.env.testing` for the run and deletes it afterwards: every
other value is a `config/*.php` default, as on a fresh checkout. Before Pest
runs, a self-check boots the app and fails the step unless it loaded that
file (and each `expectConfig` key holds its value, e.g.
`{'app.domain': 'localhost'}`). A `.env.testing` you wrote yourself is never
touched: the step fails and asks you to move it aside. A marked leftover
from a killed run is reused. The preset also clears a cached config. Without a Vite manifest it writes `public/hot`; with Passport
installed and no keys it generates a throwaway pair. Whatever it creates is
removed after the run, pass or fail. Pest runs in parallel when paratest is
installed (`QUALITY_TEST_SERIAL=1` turns that off,
`QUALITY_TEST_PROCESSES=N` sizes it).

`deps_audit` reads a baseline file: one advisory id per line, `#` comments.
No advisories is `ok`; only known ones is a `warning`; any new one is an
`error` that names the package, severity and id. Add an id to the baseline
only with a reason in the comment.

`secret_scan` scans the tracked tree, like the Elixir step.
`secretHistory: true` also scans every commit, so a key that was committed
and later deleted still fails. A history scan that saw 0 commits (a linked
worktree whose git dir isn't reachable) is a failure. Fingerprints in
`.gitleaksignore` are `path:rule:line` for the tree and
`commit:path:rule:line` for history.

The presets and the design are in [plans/quality-gate-php-node.md](plans/quality-gate-php-node.md).
