# Changelog

## 1.6.0 — 2026-12-25

### Log lines say which environment they come from (B-64)

* The Elixir, PHP and Node JSON shippers add `environment` (from
  `OPS_CENTER_ENVIRONMENT`: `test` or `live`) and `env_pair` (from
  `OPS_CENTER_ENV_PAIR`: the live project's slug of a linked test/live
  pair) to every record when OpsCenter sets them. Unset or empty: the keys
  are left out, so nothing changes for a project without an environment.
* PHP: `VictoriaLogs::environment()` / `envPair()`; `VictoriaLogs::entry()`
  and `Monolog\VictoriaLogsHandler` take them as optional trailing
  arguments; the `opscenter` channel passes them. Node: `environment()` /
  `envPair()` in `victorialogs.js`; `LogEntry` gains the two fields.
* The UDP syslog path has no structured fields and gets no environment;
  OpsCenter's log tools take it from the project instead.

## 1.5.0 — 2026-12-25

### PHP and Node ship logs as JSON to VictoriaLogs (B-62)

* Same contract as the Elixir shipper (B-313): JSON lines to
  `$VICTORIALOGS_URL/insert/jsonline` with `service` (the project slug),
  `host`, `level`, `source`, `component` and `artifact_hash`. OpsCenter
  files them under the project instead of as a host program named after
  the syslog tag.
* PHP: the `opscenter` channel uses the new
  `Monolog\VictoriaLogsHandler` when `VICTORIALOGS_URL` is set (one POST
  per record, short timeouts) and the UDP syslog handler otherwise.
  `StreamTransport` takes optional timeouts.
* Node: `createLogger()` and `opscenter-runtime-exec --logs` (`--syslog`
  stays as an alias) batch lines (100 or 1 s), flush on exit and send an
  idle line after 5 quiet minutes.
* A failed POST falls back to UDP syslog, so an insert outage does not drop
  lines. Without `VICTORIALOGS_URL` nothing changes.

## 1.4.1 — 2026-12-25

### Laravel: the TEST banner keeps the response's view (B-26)

* `Stage::rewriteResponse()` changes a response only when the banner was
  actually added, and keeps Laravel's `$original` (the View). In 1.4.0 the
  rewrite replaced it with the page string, so view data read after the
  middleware (`$response['key']`, `assertViewHas` in tests) failed with
  "Invalid JSON was returned from the route". Other stacks are unchanged.

## 1.4.0 — 2026-12-25

### TEST banner from OPS_CENTER_STAGE (B-26)

* On a test site (`OPS_CENTER_STAGE` anything but `production`, unset
  included) every HTML page gets a fixed, uncloseable banner right after
  `<body>`, the tab title gets `[TEST] ` and mail subjects get `[TEST] `.
  The banner says `TEST`, or `TEST: dati non reali / not real data` when
  `OPS_CENTER_TEST_DATA=masked`.
* Laravel and Flask: automatic. Phoenix: `OpsCenter.Runtime.StagePlug` and
  `Stage.subject/1`. Plain PHP: `Stage::startOutputBuffer()`. Next.js:
  `stageBannerProps()` / `stageTitle()` in a per-request root layout, and
  `stageMailPlugin` for nodemailer.

## 1.3.0 — 2026-12-24

### Quality gate for PHP and Node repos (new)

* `opscenter-runtime/quality` and the `opscenter-quality` CLI: the quality
  gate contract (blocking compile, per-step logs, allowlist ratchet,
  Auditor, `gate-report.json`, `ops-center/quality-gate` attestation) for
  repos that are not Elixir, with `laravel` and `nextjs` presets.
* Accepted by the OpsCenter agent harness as is:
  * the log dir is the harness's (`QUALITY_GATE_LOG_DIR`, else the
    `:erlang.phash2` dir computed with `erl`; without either, a warned
    fallback);
  * the `test` step's summary is always an ExUnit-style line
    (`N tests, M failures (K skipped)`), green or red;
  * a full gate removes the old `gate-report.json` before any step runs;
  * `cache` is `{}`; the commit status description carries the test count.
* Laravel preset: `deps` (composer install) blocks with `compile`;
  `composer validate --strict`; Pint is an error by default
  (`formatWarnOnly`), `QUALITY_FORMAT_BASE` checks a diff; `shell_syntax`;
  a test environment that needs no `.env` (throwaway `APP_KEY`, sqlite in
  memory, `public/hot` and Passport keys made and removed around the run);
  Pest in parallel when paratest is installed; `deps_audit` against an
  advisory baseline (known = warning, new = error) plus `npm audit` for
  production dependencies; optional opt-in `frontend_build`.
* `.tool-versions` drift: a major/minor mismatch fails before any step; a
  patch-level difference is a `toolchain` warning row and the steps run.
* The checkout's `.env` never reaches the Laravel suite: an empty marked
  `.env.testing` for the run, a self-check that it was loaded, a
  developer's own `.env.testing` refused; `log` broadcasting, `local` disk.
* The log dir hashes `$PWD` (unresolved) when it is the working directory,
  as the harness hashes the path as given.
* `secret_scan({history: true})` also scans git history; 0 commits scanned
  is a failure.
* CLI: profiles (`precommit`, `prepush`) that write no report, `help`,
  `QUALITY_NO_ATTEST=1`.

### Node (new)

* New package `opscenter-runtime` for Node apps (`packages/node`), with the
  same contracts as the PHP, Python and Elixir packages:
  * secret-bundle bootstrap (boot token, retry ladder, one-shot fallback,
    fail closed, URL policy);
  * heartbeat and metrics (schema v1);
  * DB-free health;
  * RFC 3164 UDP syslog.
* `opscenter-runtime-exec` runs the server with the bundle. It forwards
  signals and passes the exit code through. Optionally it copies
  stdout/stderr to syslog (`--syslog`) and runs heartbeat and metrics loops.
  Log shipping then needs no change in the app.
* Distributed like the PHP package: split to
  `kittyfromouterspace/opscenter-runtime-node`, installed from a signed tag.

### Cron check-ins (B-42)

* PHP (`CronCheckin`), Python (`checkin`, `with_checkin`) and Node
  (`cronCheckin`, `withCronCheckin`) report the runs of jobs an app schedules
  itself to OpsCenter (cron kind C): `start`, `success`, `fail`, a duration
  and an error class name. Never an error message or job output.
* Endpoint derived from `HEARTBEAT_ENDPOINT` (or `CRON_CHECKIN_ENDPOINT`),
  token `HEARTBEAT_TOKEN`; no new env. A check-in never throws and never
  fails the job.
* PHP: `CronCheckin::hooks($event, $name)` wires a Laravel scheduler event's
  `before`/`onSuccess`/`onFailure`.
  One instance can serve overlapping events: each event name keeps its own
  start time.
* Node: `withCronCheckin` sends a class only for a thrown object; a thrown
  string, number or `null` sends none (it could be an id or a name).
* The start ping can delay a job by at most 10 s (the request timeout) when
  OpsCenter does not answer.

Elixir: version only.

## 1.2.0 — 2026-12-23

### Elixir

* **Breaking: the hot upgrade endpoint is off by default.**
  `OpsCenter.Runtime.Plug` answers 404 to every request, before auth,
  unless `config :ops_center_runtime, upgrade_enabled: true`. An app that
  mounts `/runtime-upgrade` and uses hot upgrades must set it; every other
  app now exposes nothing there.
* **`POST /apply` is confined to `upgrade_dir`.** `tarball_path` must be an
  absolute `.tar.gz` path inside `upgrade_dir` (default
  `/var/lib/ops_center_runtime/upgrades`) once `..` and every symlink are
  resolved; anything else answers 400, and the upgrade reads the resolved
  path. Callers that copy the tarball to `/tmp` must copy it into
  `upgrade_dir` instead (or set `upgrade_dir`).
* **Token rotation.** `auth_token_previous` (env
  `UPGRADE_AUTH_TOKEN_PREVIOUS`) is accepted alongside `auth_token` while it
  is set; unset or empty accepts nothing extra. Both compare in constant
  time.
* **Docs.** `HeartbeatSender` describes `HEARTBEAT_TOKEN` as the subject's
  capability grant (the shared bearer only for a project without grants).

PHP and Python: version only.

## 1.1.5 — 2026-12-23

### Elixir

* **One entry point: `Toolchain.ensure/2` (B-18).** asdf itself, then every
  missing pin, then Hex and rebar for a pinned Elixir (with
  `:mix_home_base`); the first error stops it. A consumer that called only
  `ensure_installed/2` on a fresh disk failed every install with
  `bin/asdf: :enoent` and retried forever.
* **Pins from package files.** `read_pins/3` with `package_files: true`
  fills a tool `.tool-versions` leaves out: Node from `.nvmrc`,
  `.node-version` or `package.json` `engines.node`, PHP from `composer.json`
  `require.php`. Only a constraint that names one version line counts
  (Node `22`, `22.x`, `22.11.0`; PHP `8.3`, `8.3.*`, `~8.3.0`); a range
  (`^8.2`, `>=20`) gives nothing, so the default applies and a build is never
  moved to the oldest version a range allows. Order: `.tool-versions`,
  package files, defaults. New `package_pins/1`.
* **Shared PHP helpers.** New `OpsCenter.Runtime.Toolchain.PHP` with the
  build agent's pure PHP helpers, renamed: `default_php` ->
  `default_version/0`, `php_packages_for_lock` -> `packages_for_lock/2`,
  `php_extension_packages_for_lock` -> `extension_packages_for_lock/2`, the
  base list -> `base_packages/1`; `ext_package_names/1` and
  `verify_composer_installer/2` keep their names. Same lists and behaviour.
  The side-effecting parts (apk, Composer download) stay in the build agent.
* **`system_packages: :require`.** For a service that cannot run apk (an
  unprivileged one): a missing `phpNN` binary is an error naming the packages
  to add to the image, and no apk runs.

PHP and Python: version only.

## 1.1.4 — 2026-12-22

### Elixir

* **PHP from `.tool-versions` (B-5158).** `OpsCenter.Runtime.Toolchain`
  manages `php` like Erlang, Elixir and Node: `php 8.3` (or `8.3.36`) selects
  Alpine's `php83` package, installed with apk when its binary is missing and
  staged under asdf's `installs/php/<pin>`; `env/2` sets `ASDF_PHP_VERSION`.
  Alpine decides the patch level. New `php_package/1`.
* **Real Node and PHP shims.** asdf only shims a tool that has a plugin, so
  `ensure_local_plugin/2` writes a minimal one (`list-all`; `install`
  refuses) when none exists. Before this the Node override's `asdf reshim
  nodejs` failed and builds found the system `npm` on the PATH by accident.
  An existing plugin is left alone.

PHP and Python: version only.

## 1.1.3 — 2026-12-22

### Elixir

* **One SSH key handling (B-5143).** New `OpsCenter.Runtime.SshKey`:
  `private_key?/1`, `normalize/1` (a key pasted through a single-line form
  field or with CRLF line endings is repaired; a well-formed key is
  unchanged), `write!/2` (0600 before it holds the key, rename over the
  target) and `with_key_file/2` (private temp dir, removed afterwards).
  OpsCenter, the build agent and the agents add-on use it wherever a key
  from a secret is written or stored.

PHP and Python: version only.

## 1.1.2 — 2026-12-21

* `LICENSE` and `NOTICE` ship inside `packages/php` and `packages/python`, so
  the split PHP repository (and any package built from a subdirectory)
  carries the Apache-2.0 terms. No code changes.

## 1.1.1 — 2026-12-21

### PHP

* **Logs reach VictoriaLogs.** New `opscenter` log channel, defined by
  `RuntimeServiceProvider`: RFC 3164 syslog over UDP to the host, the same
  rules as the Elixir `SyslogLogger` (`OpsCenter\Runtime\Syslog`,
  `OpsCenter\Runtime\Monolog\UdpSyslogHandler`; no `ext-sockets` needed).
  Laravel's `syslog` channel, which OpsCenter used to select, writes to a
  local syslog daemon the guest does not run.
* **Installable.** Published as `kittyfromouterspace/opscenter-runtime-php`
  (split from `packages/php` at each release, signed tags); install it as a
  Composer `vcs` repository. `composer.json` no longer hard-codes
  `"version"`, so the tag decides it.

Elixir and Python: version only.

## 1.1.0 — 2026-12-18

### Security (B-4850)

* `OpsCenter.Runtime.HTTP`: every request that carries a credential
  (secret bundle, heartbeat, metrics push) verifies the server certificate
  (system CA store, hostname check), never follows redirects, and refuses
  plain http except to loopback / private-range IP literals or hosts in
  `config :ops_center_runtime, :plain_http_hosts`. The log shipper verifies
  TLS too.
* Upgrade plug: the bearer token is checked (constant-time) **before** the
  body is parsed; body size capped.
* Analytics: the client IP is the rightmost non-internal `X-Forwarded-For`
  hop; `cf-connecting-ip` is used only with `trust_cf_connecting_ip: true`.
* PHP and Python packages now follow the Elixir bootstrap rules: token-gated
  activation (an endpoint without a token is a no-op, no longer an error),
  1-3-8-20-50-120 s retry ladder, fallback deleted only after a successful
  apply (malformed fallback kept), same URL policy, no redirects, explicit
  TLS verification. New fetch-once entrypoints
  (`vendor/bin/opscenter-runtime-exec`, `python -m opscenter_runtime.entrypoint`)
  and the `OPSCENTER_RUNTIME_BOOTSTRAPPED` marker. Python heartbeat election
  uses `flock` and re-elects when the elected worker exits. PHP streams
  transport sends Content-Type once.

### Quality gate (B-4862, B-4857, B-4863)

* New `Steps.Confidentiality` (in `Best.dev_checks/1`): fails on tracked
  agent-session dirs, local databases, `/home/<user>/` paths, public IPv4
  literals, and matches of a private denylist read from
  `OPS_CENTER_DENYLIST_FILE` / `OPS_CENTER_DENYLIST` (never from the repo;
  hits are reported by pattern number only). Missing denylist: warning
  locally, failure in CI. Exceptions in `config/confidentiality_allowlist.txt`.
* **BREAKING:** `QualityGate.default_phases/1` no longer carries built-in
  per-repo phase lists; pass `:phases` (e.g. from `Best.phases/1`).
* **BREAKING:** `Steps.FleetConformance` is opt-in: it skips without
  `.opscenter/repo.json`, and the opinionated rules (`shared_docs`,
  `no_git_hooks`, `no_file_backlog`) apply only when listed in the
  manifest's `"conventions"`.
* `docs/quality-gates.md` merged into `docs/quality-gate.md`; docs, comments
  and fixtures no longer name specific deployments.

## 0.9.0

### Private metrics: push, never serve (B-3251, B-3253)

* **BREAKING (secure default):** `OpsCenter.Runtime.MetricsPlug` is a
  pass-through unless `config :ops_center_runtime, :public_metrics, true`; when
  enabled it serves only internal sources (`OpsCenter.Runtime.InternalNetwork`)
  and 404s everyone else. Until now it answered `/metrics` to the internet
  from every app mounting it on its public endpoint (BEAM stats, Erlang node
  name, internal VM IP). Deprecated — remove it from your endpoint.
* `OpsCenter.Runtime.Metrics` — the private metrics contract: collector shape,
  shared KPI names (`users_total`, `users{tier}`, `signups_total`,
  `active_users{window}`, `mrr_cents`) and the v1 wire schema with one
  `validate_payload/1` both the pusher and OpsCenter enforce.
* `OpsCenter.Runtime.Metrics.Collector` behaviour + built-in
  `Metrics.BeamCollector`. Apps add theirs with
  `config :ops_center_runtime, :metrics_collectors, [MyApp.Metrics]`.
* `OpsCenter.Runtime.MetricsPusher` (supervised): every 60 s runs each collector
  in its own task under a timeout (failures become
  `opscenter_collector_errors{collector}`), validates, and POSTs to
  `METRICS_ENDPOINT` (default: `HEARTBEAT_ENDPOINT` → `/metrics`) with
  `Bearer HEARTBEAT_TOKEN` — the project's capability grant. Separate request
  from the heartbeat. 403 (`grant_required`) backs off hourly; 422 logs the
  reason once. No-op without endpoint + token.

### Commit trailer convention (B-2008)

* `docs/agent-workflow.md` §1: Conventional Commit subject plus a
  `Ticket: B-NNN` git trailer on every commit (`Ticket: none` for
  chores), the basis for joining commits to deploys and incidents.

### Fleet conformance step + repo manifest (B-2007)

* `OpsCenter.Runtime.QualityGate.Steps.FleetConformance` — the first shared
  step. Validates `.opscenter/repo.json` (schema 1) and the fleet conventions:
  manifest doc paths exist, AGENTS.md carries the gate command and cites
  the shared docs, no `.githooks/`, no tracked file backlog outside
  `legacy_backlog`, no tracked `.claude/settings.local.json`. Warns when
  no `gate.fix_command` is declared.
* `docs/repo-manifest.md` — the manifest schema; adoption guide step 5.
* `docs/agent-workflow.md` §4 — AGENTS.md is the canonical instruction
  file; other harness files are pointers.

### Gate report + attestation (B-2006)

* `OpsCenter.Runtime.QualityGate.Report.write/2` — `gate-report.json` in the
  log dir: schema 1, repo, HEAD SHA, dirty flag, toolchain, status, and
  per step `{name, status, duration_ms, log, summary}`. The runner now
  records each step's wall time as `duration_ms` in its result.
* `Report.attest/2` — posts the report as the `ops-center/quality-gate` GitHub
  commit status on its SHA via `gh api`. Refuses (returns `{:skip,
  reason}`) a dirty tree, a SHA that is not HEAD, an unpushed commit, or
  a missing report. the coding agent's AutoMerge consumes the status.

### Per-checkout gate log dir (B-2004)

* The default `log_dir` is now per checkout:
  `<tmp>/quality-gate/<repo dir>-<path hash>/`
  (`OpsCenter.Runtime.QualityGate.default_log_dir/1`). Before, every fleet repo
  and every worktree wrote `latest-<step>.log` into one shared
  `<tmp>/quality-gate-results/`, so parallel gates overwrote each other's
  logs and an agent following the single-run rule could read another
  checkout's result.
* `run/2` and `fix/2` results carry `:log_dir`; `print_report/1` prints
  a `logs:` line naming it.

## 0.8.0 (2026-10-13)

### Quality gate fix mode + fleet workflow docs (B-1998, B-1999)

* `OpsCenter.Runtime.QualityGate.fix/2` — fix mode for the shared runner. A
  repo declares `fixable_steps/0`; the runner calls each module's `fix/1`
  **sequentially** (fixes mutate the working tree — two concurrent
  rewriters are a race), logs per step exactly like a gate run, and
  returns `changed`: the working-tree paths that became dirty while fixes
  ran, so the caller can print "commit this, then re-run the gate".
* `OpsCenter.Runtime.QualityGate.Step` gains the optional `fix/1` callback.
  `run/1` stays side-effect-free; `fix/1` is for mechanical repairs only
  (apply formatting, rebuild a derived artifact). If a repair needs
  judgment, the step fails with instructions instead.
* `docs/quality-gate.md` — the gate philosophy and mechanics, fix mode,
  and how to adopt the gate in a repo.
* `docs/agent-workflow.md` — the fleet-wide "how we work": ops_center
  backlog over MCP as required tooling, the gate as the only gate,
  enforced change artefacts, the skills layout, OpenSpec for full stories.
* Replaces git hooks: pre-commit/pre-push wrappers move into the gate (verification) and fix
  mode (repair). Hooks are invisible, per-clone, and bypass the gate's
  logging; there is no hook left that the gate does not cover.

## 0.7.0 (2026-10-11)

### Shared quality gate runner — the codebase's fitness function

`OpsCenter.Runtime.QualityGate` is a shared runner for repo quality gates. It
owns the machinery every gate needs (phased parallel execution, per-step
logging, allowlist ratchets, toolchain assertions) once, and each repo implements
its own steps via `OpsCenter.Runtime.QualityGate.Step`.

* `OpsCenter.Runtime.QualityGate` — the runner. Phased execution
  (`:compile` blocks; `:dev_checks`/`:security` parallel; `:tests`/`:types`
  serial), bounded concurrency, per-step timestamped logs with
  `latest-<step>.log` symlinks, stale-symlink cleanup for skipped phases,
  and a `.tool-versions` assertion before anything runs. Disabled by
  default — no consumer wiring required.
* `OpsCenter.Runtime.QualityGate.Allowlist` — the ratchet: known debt is
  tolerated, new violations fail. File-based (`config/quality_allowlist.txt`,
  `step:file[:line]` entries), so debt is diff-able in git. `record/2`
  marks debt; `update/2` re-seeds after cleanup.
* `OpsCenter.Runtime.QualityGate.Step` — the behaviour each repo's steps
  implement (`run/1 -> %{status:, output:, error:}`). Steps stay
  repo-specific.
* `OpsCenter.Runtime.quality_gate/2` facade delegate.

The allowlist is the same data structure the agent-side fitness layer
(B-1931) needs for known-debt tracking: the agent's fitness function
should distinguish NEW failures from known failures, exactly as the gate
distinguishes new code debt from existing debt.

## 0.6.0

### Breaking change — `OpsCenter.Runtime.HealthPlug` custom checks default to informational

Custom health checks registered via `config :ops_center_runtime, health_checks: [...]`
are now **informational by default** — they appear in the response body's
`checks` map but **do not** influence the top-level `status` or the HTTP
status code.

**Migration**: projects that *want* the prior strict behaviour MUST set:

```elixir
config :ops_center_runtime, custom_checks_mode: :strict
```

For everyone else, the new default is the correct one. `/health` is used by
HAProxy as a liveness probe; conflating liveness with readiness (which is what
the old strict-default did) means a single Patroni failover blip flips `/health`
to 503 and yanks the backend for ~30s of user-visible 5xx. The 2026-05-18
the production outage that motivated this change is the reference incident.

After this bump, projects can register DB checks for observability without
risking a flap. The check failures are visible in the `checks` map, but the
HTTP status answers exactly one question: "is the endpoint bound?"

## 0.4.1 (2026-05-22)

* fix(secrets): start ssl app before inets for HTTPS bootstrap requests

## 0.4.0

* `OpsCenter.Runtime.HeartbeatSender` becomes a transitive supervision-tree child
  of any consuming application. Eliminates the per-project inline-copy
  pattern.
* `OpsCenter.Runtime.Cluster.Connector` reads `CLUSTER_NODES`, retries
  `Node.connect/1` every 5s. Replaces libcluster for tenant projects.
* `OpsCenter.Runtime.Secrets.bootstrap!/0` fetches a sealed bundle from OpsCenter
  at boot, applies into `:persistent_term`. Plaintext never touches disk.
