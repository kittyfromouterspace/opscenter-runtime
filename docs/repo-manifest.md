# The repo manifest — `.opscenter/repo.json`

A repo can describe itself in one machine-readable file, so an
agent (a coding agent, a script) learns how to verify,
navigate and judge a change in **any** repo from the same place, instead
of parsing different prose layouts. The `fleet_conformance` gate step
(`OpsCenter.Runtime.QualityGate.Steps.FleetConformance`) validates it on every
gate run; without a manifest the step skips (opt-in).

## Schema 1

```json
{
  "schema": 1,
  "name": "my_app",
  "ops_project": "my_app",
  "gate": {
    "command": "scripts/quality.sh gate",
    "fix_command": "scripts/quality.sh fix",
    "test_command": "scripts/quality.sh test",
    "attest": true
  },
  "docs": {
    "agents": "AGENTS.md",
    "onboarding": "docs/onboarding.md"
  },
  "risk_paths": [
    "priv/repo/migrations/**",
    "lib/my_app/policies/**",
    "config/runtime.exs"
  ],
  "deploy": { "strategy": "vm_swap", "health_path": "/health" },
  "conventions": ["shared_docs", "no_git_hooks", "no_file_backlog"],
  "legacy_backlog": []
}
```

| Key | Required | Meaning |
|---|---|---|
| `schema` | yes | Always `1` for this version. |
| `name` | yes | Repo name (matches the directory and GitHub repo). |
| `ops_project` | no | The OpsCenter project slug, for backlog, deploys and incidents. Omit for libraries. |
| `gate.command` | yes | The full gate. AGENTS.md must mention this exact string. |
| `gate.fix_command` | warn | Fix mode (`docs/quality-gate.md`). Missing → a warning. |
| `gate.test_command` | no | The inner-loop test command (takes file args). |
| `gate.attest` | no | `true` when the gate posts the `ops-center/quality-gate` commit status, so automation can require it. |
| `docs.agents` | yes | The canonical agent instructions (AGENTS.md). |
| `docs.*` | no | Entry points an agent should read, in order of need. Every path must exist. |
| `risk_paths` | no | Globs whose changes deserve extra scrutiny (migrations, auth/policies, deploy and runtime config, money). Reviewers and coding agents weigh a diff touching them as riskier. |
| `deploy` | no | How the repo ships: OpsCenter `deploy_strategy` and the health path. |
| `conventions` | no | Opt-in rules: `shared_docs` (AGENTS.md cites this library's quality-gate.md and agent-workflow.md), `no_git_hooks` (no `.githooks/`), `no_file_backlog` (no tracked `BACKLOG.md` / `docs/backlog/**`). Unknown names fail. |
| `legacy_backlog` | no | With `no_file_backlog`: path prefixes of a frozen file backlog that may stay tracked (e.g. `["docs/backlog/"]`). |

## Adding a manifest to a repo

1. Write `.opscenter/repo.json` (start from the example above).
2. Make AGENTS.md mention `gate.command` (and, with `shared_docs`, cite
   `deps/ops_center_runtime/docs/quality-gate.md` and
   `deps/ops_center_runtime/docs/agent-workflow.md`).
3. `Best.dev_checks/1` already includes the step; otherwise add
   `OpsCenter.Runtime.QualityGate.Steps.FleetConformance` to `:dev_checks`.
4. `scripts/quality.sh fleet_conformance`, fix what it reports.

Changing the schema: add keys freely (readers ignore unknown keys); bump
`schema` only for a breaking change, and teach the step both versions for
one rollout.

## PHP package release (split repository)

The PHP package is published as its own repository so Composer can install
it: `kittyfromouterspace/opscenter-runtime-php`. At each runtime release,
after the monorepo tag `vX.Y.Z` is signed:

```bash
git subtree split --prefix packages/php -b php-split vX.Y.Z
git push git@github.com:kittyfromouterspace/opscenter-runtime-php.git php-split:main
# sign the same version on the split commit, push the tag
```

Never commit to the split repository directly; it is rebuilt from here.

## Node package release (split repository)

npm can't install a package from a subdirectory of a git repository, so the
Node package is published the same way:
`kittyfromouterspace/opscenter-runtime-node`. At each runtime release, after
the monorepo tag `vX.Y.Z` is signed:

```bash
git subtree split --prefix packages/node -b node-split vX.Y.Z
git push git@github.com:kittyfromouterspace/opscenter-runtime-node.git node-split:main
# sign the same version on the split commit, push the tag
```

The monorepo already holds `vX.Y.Z`, so sign the split tag under a temporary
local name and push it as `refs/tags/vX.Y.Z` (the same applies to the PHP
split). Before tagging, `npm pack --dry-run` in the split must list only
`files` from `package.json`.

An app pins it in `devDependencies`:
`"opscenter-runtime": "github:kittyfromouterspace/opscenter-runtime-node#vX.Y.Z"`;
the lockfile then pins the commit.

Never commit to the split repository directly; it is rebuilt from here.
