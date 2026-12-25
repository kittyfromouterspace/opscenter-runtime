# OpsCenter Runtime

Framework integration libraries that make an application runnable and observable by OpsCenter: sealed-secret bootstrap, heartbeat, health, metrics, drain signalling.

| Package | Ecosystem | Path |
|---|---|---|
| `ops_center_runtime` (Elixir) | Mix / OTP | this repo root (`lib/ops_center/runtime/`) |
| `ops-center/runtime` (PHP) | Composer | `packages/php/` |
| `opscenter-runtime` (Python) | PyPI/uv | `packages/python/` |
| `opscenter-runtime` (Node) | npm (git install) | `packages/node/` |

The names differ by ecosystem convention and are canonical as listed: the
Hex/Mix app `ops_center_runtime` (modules `OpsCenter.Runtime.*`), the Composer
package `ops-center/runtime` (namespace `OpsCenter\Runtime`), and the Python
distribution `opscenter-runtime` (import `opscenter_runtime`). The Node package
`opscenter-runtime` (ES modules, `bin/opscenter-runtime-exec`) follows the
Python name. They are not renamed to match each other, because existing
installs depend on them.

All three implement the same wire contracts (bundle fetch, heartbeat payload, metrics schema v1) and are versioned together at 1.1.0. See `docs/quality-gate.md` for the quality gate runner and its shared steps.

## TEST banner (B-26)

`OPS_CENTER_STAGE` (set by Ops Center: `production` for a live or platform
project, `test` otherwise; unset counts as test) turns into a banner at the
top of every HTML page, `[TEST] ` in the tab title and `[TEST] ` in mail
subjects. Phoenix: `plug OpsCenter.Runtime.StagePlug` in the endpoint and
`OpsCenter.Runtime.Stage.subject/1` for mail. PHP, Python and Node: see
their READMEs (automatic in Laravel and Flask).

## Transport security

Calls that carry a credential (secret bundle, heartbeat, metrics push) go
through `OpsCenter.Runtime.HTTP`: https verifies the server certificate against
the system CA store with hostname checking; plain http is accepted only to
loopback and private-range IP literals (a host-local bridge) or to hosts you
list explicitly:

```elixir
config :ops_center_runtime, :plain_http_hosts, ["ops.bridge.internal"]
```

Redirects are never followed. The PHP and Python packages apply the same rule
(`OPSCENTER_PLAIN_HTTP_HOSTS` env, comma-separated).
