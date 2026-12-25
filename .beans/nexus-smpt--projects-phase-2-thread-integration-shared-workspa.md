---
# nexus-smpt
title: 'Projects Phase 2: Thread integration, shared workspace, and delete cascade'
status: completed
type: feature
priority: normal
created_at: 2026-12-24T18:38:09Z
updated_at: 2026-12-25T00:15:24Z
parent: nexus-ul0u
blocked_by:
    - nexus-paoe
---

Implement docs/plans/projects.md Phase 2: optional project_slug on thread create, frozen brief appended to system_prompt, shared projects/<slug> workspace replacing local 'workspace' (keeping tmp/<thread_id>), create_dm inheritance, persistence-first project soft-delete archiving threads + setting read_only + tombstoning workspace + cancelling/awaiting in-flight workers via gc.cleanup_async_after(..., worker_pids), and refusing Restore on read_only threads.

## Summary of Changes

- Extended `thread.ThreadMeta` and `thread.ThreadSummary` with `project_slug: Option(String)` and `read_only: Bool`, updated `insert_thread.sql` (including `w.kind in ('bot', 'project')` in `ws_main`), `get_thread.sql`, and `list_summaries.sql`, regenerated `src/nexus/store/sql.gleam` via `squirrel`, and updated `persist.gleam` and `test/store_mock.gleam`.
- Added `project.format_brief` and `project.append_brief` and extended `thread_create.create_thread_from_bot_in_project` to resolve active projects (refusing unknown/archived), freeze non-empty briefs onto new threads' `system_prompt`, and pass `project_slug` + `project_brief` in `thread_registry.NewThread`.
- Updated `thread_registry` workspace allocation to bind `projects/<slug>` via `store.ensure_project_workspace` when `project_slug` is `Some` (overriding bot `workspace_mode` while keeping per-thread ephemeral `tmp/<id>`).
- Propagated `project_slug`, shared project workspace, and frozen project brief in `create_dm` via `projects_name`.
- Wired `project_registry` soft-delete -> `thread_registry.notify_project_deleted` (syncing live + dormant `ThreadMeta` as `archived = True, pinned = False, read_only = True`, detaching `workspaces`, notifying live actors with `SetArchived(True)`, cancelling/collecting in-flight turn workers into `workspace_gc.cleanup_async_after`, and deferring to boot sweep on uncertain workers); refused `SetArchived(_, False)` on `read_only` threads.
- Added offline tests in `test/project_test.gleam` and `test/project_threads_test.gleam`, extended `src/nexus/store/contract.gleam` (`projects_and_workspaces`), and verified `gleam format --check src test`, `squirrel check`, `nexus/store/verify` (14/14), and `gleam test` (1391 passed, 0 failures).
