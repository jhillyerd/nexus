---
# nexus-au1g
title: Build external-agent routing docs and bundled nexus self-knowledge docs
status: completed
type: task
priority: normal
created_at: 2026-12-27T17:34:28Z
updated_at: 2026-12-27T17:39:37Z
---

Build out nexus documentation for two audiences:
1. External agents installing, deploying, and operating nexus (`llms.txt`, `README.md` link, and auditing `docs/` for prerequisites, verification commands, and common footguns).
2. Curated runtime self-knowledge docs under `priv/docs/` (aligned with `docs/plans/skills.md` §5a for `read_skill("nexus")` / `read_skill("nexus", "<topic>.md")`), plus an offline `gleam test` check to prevent index link drift.

## Checklist
- [x] Audit `docs/` and `priv/` packaging in Nix flake and Docker
- [x] Create `llms.txt` at repo root and link from `README.md`
- [x] Update `docs/` (`configuration.md`, `deploy.md`, `nixos.md`, `api.md`, `node-tui.md`, `mcp-oauth.md`) with prerequisites, verification commands, and footguns
- [x] Write curated self-knowledge docs under `priv/docs/` (`INDEX.md` + topic guides)
- [x] Add offline `test/docs_test.gleam` check for index/link integrity
- [x] Run `gleam format` and `gleam test`


## Summary of Changes

- Confirmed `priv/` is already packaged automatically in `gleam export erlang-shipment`, `nix/package.nix` (`fileset` includes `../priv`), and `deploy/Dockerfile` (`.dockerignore` includes `!priv/`).
- Added `llms.txt` at repo root mapping operator/agent intents to exact docs plus critical footguns, and linked both `llms.txt` and `priv/docs/INDEX.md` from `README.md`.
- Audited and updated `docs/configuration.md`, `docs/deploy.md`, `docs/nixos.md`, `docs/api.md`, `docs/node-tui.md`, and `docs/mcp-oauth.md` with crisp prerequisites, health-check/verification commands, accurate auth/role semantics (`/setup`, `NEXUS_UI_TOKEN`), and footguns (`NEXUS_ENCRYPTION_KEY`, `DATABASE_URL` vs `NEXUS_PG_*`, `NEXUS_WORKSPACE_SANDBOX=none`).
- Added curated runtime self-knowledge docs under `priv/docs/` (`INDEX.md` + 8 topic guides: `bots.md`, `channels.md`, `projects.md`, `workspaces.md`, `remote-nodes.md`, `plugins-mcp.md`, `compaction.md`, `configuration.md`) aligned with `docs/plans/skills.md` §5a.
- Added offline `test/docs_test.gleam` verifying `priv/docs/INDEX.md` link resolution, full topic coverage, and size budgets (always runs including Nix `checkPhase`), plus `llms.txt` and `README.md` link integrity in full repo checkouts.
- Rebased branch onto `origin/main` (`6e32db5`, PR #303) and verified `gleam format --check src test` and `gleam test` (1406 passed).
