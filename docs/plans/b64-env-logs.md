# B-64: every log line says which environment it comes from

## Problem

A product can run as a test project and a live project (core's
environments model: `Project.environment` is `test`, `live` or unset, and a
live project can be linked to its test project). Their log lines look the
same in VictoriaLogs: `service` is the project slug and nothing else says
whether a line came from test or live, or that the two projects are one
product.

Core (OpsCenter) will export two variables to every app (core plan:
`docs/plans/b64-env-logs.md` in ops-center):

| variable | value | set when |
|---|---|---|
| `OPS_CENTER_ENVIRONMENT` | `test` or `live` | the project is a test project, or the live member of a linked pair |
| `OPS_CENTER_ENV_PAIR` | the live project's slug | the project is either member of a linked pair |

Neither is set for a project without an environment (and, to keep those
projects' env byte-identical, for a live project with no test project). An
absent field means "none" or "not known here"; core answers environment
questions from its own database, which is the authority.

`OPS_CENTER_STAGE` (B-26) is not reused: it has two values (`production`,
`test`), counts an unmarked project as test and a platform project as
production, so it cannot tell test from unset or live from platform.

## Change

Every JSON shipper adds two fields to every record when the variable is
set and not empty:

| field | from |
|---|---|
| `environment` | `OPS_CENTER_ENVIRONMENT` |
| `env_pair` | `OPS_CENTER_ENV_PAIR` |

Values are passed through as they are (trimmed). Unset or empty: the key is
left out, like every other field without a value. No other field changes.

- **Elixir** `OpsCenter.Runtime.VictoriaLogsLogger.build_entry/1`.
- **PHP** `VictoriaLogs::environment()`, `VictoriaLogs::envPair()`;
  `VictoriaLogs::entry()` takes two optional trailing arguments;
  `VictoriaLogsHandler` takes `environment` and `envPair` (optional, at the
  end, so positional callers keep working); `Syslog::laravelChannel()` passes
  them in `handler_with`, read when the channel is built like the other
  values.
- **Node** `environment(env)`, `envPair(env)`; `buildEntry()` adds the
  fields, so `createShipper`, `createLogger` and `opscenter-runtime-exec
  --logs` (and its idle line) carry them.
- **Python**: no JSON shipper yet (Flask apps log over syslog), so nothing
  to change. Noted for when it gets one.

## Syslog fallback

The UDP syslog path (no `VICTORIALOGS_URL`, or a failed POST) has no
structured fields: VictoriaLogs files those lines under `app_name` (the tag)
and `hostname` (the VM name). They get no `environment`. Core's log tools
already match such lines to their project (B-61: `app_name` = slug and
`hostname` = the slug's VM name) and take the environment from the project
in the database, so the environment filter still finds them.

Putting the environment into syslog some other way was considered and left
out: the tag must stay the slug (B-61 matching depends on it), the host
rsyslog template drops RFC 5424 structured data, and a marker in the
message text would be parsed by nothing.

## Tests first

- Elixir `victoria_logs_logger_test.exs`: with both variables set the entry
  carries `environment` and `env_pair`; unset or empty, neither key is
  present.
- PHP `tests/run.php`: `environment()`/`envPair()` read the variables;
  `entry()` with them carries both fields, without them leaves them out;
  `laravelChannel()` passes them; the handler's POSTed line carries them;
  the end-to-end record carries them.
- Node `victorialogs.test.js`: `buildEntry()` with and without the
  variables; the shipper's POSTed line and the idle line carry them;
  `exec.test.js`: an exec'd process's lines carry them.

## Release

Runtime 1.6.0 (CHANGELOG, `mix.exs`, `package.json`, PHP split tag). An app
gets the fields once it bumps to 1.6.0 and core sets the variables (core
release after the v1.1.41 freeze). Either order is safe: an old runtime
ignores the variables; a new runtime without them sends what it sends
today.

## Not in this change (owner decisions, B-64 parts 4 and 5)

- Retention and redaction stay the same in every environment (30 days,
  owner 2026-12-25). Per-environment retention would be a VictoriaLogs-side
  rule keyed on the new `environment` field, or a separate stream; it can be
  added later without a shipper change.
- Slug naming for a test project whose live twin takes the bare name is
  B-65.

Ticket: B-64
