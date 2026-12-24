---
# nexus-paoe
title: 'Projects Phase 1: Schema, Store, and project_registry'
status: todo
type: feature
priority: normal
created_at: 2026-12-24T18:38:09Z
updated_at: 2026-12-24T20:31:25Z
parent: nexus-ul0u
---

Implement docs/plans/projects.md Phase 1: migration 0013_projects.sql (project table with slug text PK + deleted_at soft-delete, workspace.project_slug, thread.project_slug + read_only), SQL queries + squirrel regen, src/nexus/project.gleam, ProjectWorkspace variant on store.WorkspaceKind (encoder/decoder + ref/GC tests), store + store_mock updates, project_registry actor + boot supervision, and offline unit tests.
