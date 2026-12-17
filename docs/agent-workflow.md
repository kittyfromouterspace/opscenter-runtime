# How we work — agent and developer workflow

A shared spine for repos that use this library's quality gate. Each repo's
AGENTS.md carries the repo-specific detail; this document holds the parts
that are the same everywhere. Repos opt in to checking it with the
`shared_docs` convention of the `fleet_conformance` step
([repo-manifest.md](repo-manifest.md)).

## 1. The backlog lives in a tracker, not in repo files

- Tickets (e.g. `B-NNN`) live in your tracker — OpsCenter's backlog over
  its MCP server, or any other. File-based backlogs in the repo drift and
  fork; the `no_file_backlog` convention fails the gate when one appears
  (a frozen legacy set can be allowed via `legacy_backlog`).
- Agents: if the tracker tools are not available in your session, say so
  plainly; do not silently fall back to files.
- Ticket lifecycle: claim before starting → mark implemented when code
  lands on a branch → ship with a **narrative** summary after merge/deploy
  (write what a reader at 2 AM needs) → release the claim.

### Commits carry their ticket

Every commit names its ticket in a git trailer, so tooling can join
commit → ticket → deploy → incident:

```
fix(billing): retry the invoice webhook on 502 (B-2012)

The provider returns 502 during its deploys; we dropped the event.

Ticket: B-2012
```

- Subject: Conventional Commits (`feat|fix|docs|chore|refactor|test|perf(scope): …`).
- Trailer `Ticket: B-NNN` — repeat it for several tickets; `Ticket: none`
  for a chore. Trailers are machine-readable
  (`git log --format='%(trailers:key=Ticket,valueonly)'`); a number in the
  subject alone is not.

## 2. The quality gate is the merge guard

See [quality-gate.md](quality-gate.md). Run `scripts/quality.sh gate`
before every push; `scripts/quality.sh fix` repairs what is mechanically
repairable — commit its changes, then re-run `gate`. No git hooks;
enforcement is deliberate, logged and auditable.

## 3. New code carries its artefacts — enforced, not requested

Conventions that agents forget become gate steps. A typical branch-diff
"artefacts" check fails on:

- a new public boundary function without a touched test file,
- a schema change without its migration,
- anything resurrecting retired systems,

and warns when a touched path is cited by onboarding docs (re-verify the
claim). Decide your artefacts, write the branch-diff check, wire it as a
gate step; it should skip cleanly on `main`.

## 4. Agent guidance lives in AGENTS.md and skills

- **AGENTS.md is the canonical instruction file** (the agents.md standard;
  Claude Code reads CLAUDE.md). Put the rules every agent must follow —
  the gate command, the backlog requirement, the entry points — in
  AGENTS.md, under ~300 lines; link out for detail. Other harness files
  are pointers or symlinks, never independent copies.
- **`.opscenter/repo.json`** ([repo-manifest.md](repo-manifest.md)) is the
  machine-readable twin: gate commands, doc entry points, risk paths.
- Repo skills live in `.claude/skills/<name>/SKILL.md` (other harnesses
  can read the same file through a symlink).
- Documentation agents must trust cites **paths, not prose**, and a gate
  step should fail when a cited path disappears.
- Agent session state (`.claude/` local files, `.opencode/`, `.serena/`)
  is never committed; the `confidentiality` gate step fails on it.

## 5. Bigger stories get a written plan

For full story-to-feature work, write a plan or spec (proposal → design →
tasks) with human checkpoints before implementation and before closing,
cross-linked with the ticket. Small fixes skip the ceremony; the artefacts
check is the floor for every change.
