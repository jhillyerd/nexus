# Projects

A nexus **project** is a shared collaboration space and data-partitioning boundary managed in **Settings → Projects** (web UI over `/ws`; no JSON REST API).

## What a Project Provides

1. **Shared managed workspace:** When `NEXUS_WORKSPACE_ROOT` is set, threads assigned to a project — and any inter-bot DM channels spawned from them — share one managed directory (`<NEXUS_WORKSPACE_ROOT>/projects/<slug>`) instead of isolated per-thread or per-bot directories. Each thread still gets its own ephemeral temp directory (`tmp/<id>`).
2. **Project brief:** An optional short description frozen into each new project thread's system prompt at creation (preserving KV-cache stability).
3. **Plugin data partitioning:** Compiled-in plugins receive the active project's immutable `slug` and display `name` via trusted server-side call context, so plugins can scope data per project without asking the model to pass a project ID.

## Lifecycle & Rules

- **Slug:** immutable lowercase identifier (`^[a-z0-9][a-z0-9_-]*$`, 1–64 characters; reserved names `all`, `none`, `new`, `default`, `system`, `tmp`, `threads`, `bots`, and `projects` are rejected). Display `name` and `brief` are editable, affecting new threads.
- **Archiving:** reversible soft-hide from project pickers; existing threads remain readable.
- **Deleting:** permanently marks the project deleted and reserves its slug so old references are never silently reused.
- **Assignment:** pick a project when composing a new thread, or filter the sidebar by project.
