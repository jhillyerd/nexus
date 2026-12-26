---
# nexus-ul0u
title: 'Projects: shared workspace, brief, and plugin partitioning'
status: completed
type: epic
priority: normal
created_at: 2026-12-24T18:38:01Z
updated_at: 2026-12-26T19:25:53Z
---

Add first-class Projects to Nexus (see docs/plans/projects.md): immutable slug PK + mutable display name + optional brief, shared managed workspace (projects/<slug>) replacing local 'workspace' for project threads and inherited bot DM channels, deletion archiving threads as read-only + tombstoning workspace, CallContext for compiled-in plugins, and Lustre UI management (no new HTTP API).



## Summary of Changes
Completed all 4 phases of `docs/plans/completed/projects.md` (schema/store/registry, shared workspace/brief/delete cascade, plugin `CallContext`, and Lustre UI).
