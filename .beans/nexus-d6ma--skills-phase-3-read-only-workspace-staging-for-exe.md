---
# nexus-d6ma
title: 'Skills Phase 3: read-only workspace staging for executable scripts'
status: completed
type: feature
priority: high
created_at: 2026-12-29T23:56:29Z
updated_at: 2026-12-30T00:18:14Z
---

Implement Phase 3 of docs/plans/skills.md: read-only workspace staging for bundled skill files and executable scripts.

- [x] Extend workspace GC contract (store.SkillWorkspace, tombstone_workspaces_for_threads.sql, store_mock, contract tests, workspace_gc tests)
- [x] Add skill staging helper to lazily materialize bound skill_file rows into <workspace_root>/skills/<thread_id>/<skill_name>/... with 0o555/0o444 permissions and a tracked kind='skill' workspace row
- [x] Mount staged skills dir read-only in workspace.build_spawn_plan_with_skills (bwrap --ro-bind <dir> /skills + NEXUS_SKILLS_DIR=/skills, nono --read <dir> + NEXUS_SKILLS_DIR=<dir>, none NEXUS_SKILLS_DIR=<dir>)
- [x] Wire lazy skill staging into Environment and read_skill mounted-path hint (when thread has local workspace + bundled files)
- [x] Add offline unit tests (env_test, skill_test, workspace_gc_test, thread_registry_test, contract) and live sandbox escape probes in nexus/workspace/verify
- [x] Run gleam format, gleam test, squirrel check, and live verification

## Summary of Changes

Implemented Phase 3 of `docs/plans/skills.md` (read-only workspace staging for executable skill scripts):
- Extended `store.WorkspaceKind` with `SkillWorkspace` (`"skill"`), added `ensure_skill_workspace` (`insert_skill_workspace.sql` / `get_skill_workspace.sql`), updated `tombstone_workspaces_for_threads.sql` to tombstone `kind = 'skill'` rows atomically on thread delete/prune, and updated `store_mock` and `contract.gleam`.
- Added `src/nexus/workspace/skill_stage.gleam` to lazily register the `kind = 'skill'` workspace row before touching disk, materialize bound DB `skill_file` rows into `<workspace_root>/skills/<thread_id>/<skill_name>/<rel_path>` via atomic temp-write + chmod (`0o555` executable / `0o444` read-only) + rename, and prune stale files.
- Extended `workspace.Environment` with `stage_skills: Option(SkillStager)` and `workspace.build_spawn_plan_with_skills` to mount staged skills read-only (`bwrap --ro-bind <dir> /skills` + `NEXUS_SKILLS_DIR=/skills`, `nono --read <dir>` + `NEXUS_SKILLS_DIR=<dir>`, `none` `NEXUS_SKILLS_DIR=<dir>`).
- Wired lazy staging and backend-aware `read_skill` mounted-path hints into `thread_registry.gleam` (`create`, `hydrate`, `refresh`) and `skill.build_loader_with_staging`.
- Verified with `gleam format --check`, `squirrel check`, `gleam test` (1433 passed), live Postgres `nexus/store/verify` (15 passed), and live `bwrap` + `nono` sandbox escape probes in `nexus/workspace/verify` (20 passed).
