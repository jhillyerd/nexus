---
# nexus-8d3g
title: Move skills plan to completed and add skills self-knowledge docs
status: completed
type: task
priority: normal
created_at: 2026-12-30T01:02:29Z
updated_at: 2026-12-30T01:05:13Z
---

Move docs/plans/skills.md to docs/plans/completed/skills.md now that Phases 1-3 are merged (#305, #307, #308), add priv/docs/skills.md, and update priv/docs/INDEX.md, llms.txt, README.md, and skill_builtin.gleam.

## Summary of Changes

- Confirmed all scheduled phases of `docs/plans/skills.md` (Phase 1 `#305`, Phase 2 `#307`, Phase 3 `#308`) are merged on `origin/main`.
- Moved `docs/plans/skills.md` to `docs/plans/completed/skills.md` and marked frontmatter `status: completed`.
- Added `priv/docs/skills.md` and indexed it in `priv/docs/INDEX.md`.
- Updated `llms.txt`, `README.md`, and `src/nexus/skill_builtin.gleam` to cover the shipped skills feature and point to `docs/plans/completed/skills.md`.
- Verified `gleam format --check src test` and `gleam test` (1434 passed).
