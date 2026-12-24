---
# nexus-paoe
title: 'Projects Phase 1: Schema, Store, and project_registry'
status: completed
type: feature
priority: normal
created_at: 2026-12-24T18:38:09Z
updated_at: 2026-12-24T22:40:47Z
parent: nexus-ul0u
---

Implement docs/plans/projects.md Phase 1: migration 0013_projects.sql (project table with slug text PK + deleted_at soft-delete, workspace.project_slug, thread.project_slug + read_only), SQL queries + squirrel regen, src/nexus/project.gleam, ProjectWorkspace variant on store.WorkspaceKind (encoder/decoder + ref/GC tests), store + store_mock updates, project_registry actor + boot supervision, and offline unit tests.

## Summary of Changes

- Added `sql/migrations/0013_projects.sql` (`project` table with immutable `slug` PK + `archived_at` / `deleted_at`, `workspace.project_slug` + `workspace_project_live`, `thread.project_slug` + `read_only`).
- Added project & project-workspace SQL queries under `src/nexus/store/sql/`, updated `unarchive.sql` (`and not read_only`) and `insert_workspace.sql` (`project_slug`), and regenerated `src/nexus/store/sql.gleam` via `squirrel`.
- Added pure domain module `src/nexus/project.gleam` (types, slug normalization/validation/suggestion, name/brief validation, PATCH merge).
- Added `ProjectWorkspace` variant + `workspace_kind_from_string` + `ProjectWorkspaceRef` + `DeletedProject` + project store operations to `src/nexus/store.gleam`, `src/nexus/store/persist.gleam`, and `test/store_mock.gleam`.
- Added `src/nexus/project_registry.gleam` actor and wired it into `src/nexus/boot.gleam`'s `OneForAll` root supervisor right alongside `bot_registry`.
- Added offline tests in `test/project_test.gleam`, `test/project_registry_test.gleam`, `test/workspace_gc_test.gleam`, and `test/migrate_test.gleam` (1385 passed, `squirrel check` clean, `nexus/store/verify` 14/14 passed).
