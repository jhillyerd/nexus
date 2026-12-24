---
title: Nexus — Projects (shared workspace, brief, and plugin partitioning)
status: planned
tags: [computing, self-hosting, local-llm, agents, gleam, beam, projects, workspaces, plugins, ui]
updated: 2026-12-24
---

# Projects: Shared Collaboration Space & Plugin Partitioning

**Thesis.** Unlike coding agents that bind a "project" to a user-supplied
directory on disk, a Nexus **project** is a Nexus-native collaboration and
data-partitioning boundary:

1. **Shared managed workspace:** Threads in a project (and any bot-to-bot DM
   channels they spawn) share one managed workspace directory under
   `NEXUS_WORKSPACE_ROOT` (`projects/<slug>`) rather than isolated per-thread
   or per-bot directories, so multiple bots can collaborate on files directly.
2. **Project brief:** An optional short description/context frozen into new
   threads' system prompts at creation (task-specific instructions belong on
   future entities such as cron tasks or webhook handlers).
3. **Plugin data partitioning:** Compiled-in plugins receive the active
   project's immutable `slug` (and display `name`) on every tool call via a
   trusted-side `CallContext`, allowing plugins to partition their own data
   without asking the LLM to pass a project identifier.
4. **No HTTP API:** Following `AGENTS.md`, Projects are managed through a
   `project_registry` actor and the Lustre server-component UI over `/ws` — no
   new REST/JSON routes are added.

---

## Design summary

### 1. Identity & Schema (`sql/migrations/0013_projects.sql`)

Singular tables, unquoted-safe names, `timestamptz` timestamps, `text PRIMARY
KEY` matching `plugin` (`0006`) and `mcp_server` (`0007`):

```sql
CREATE TABLE project (
  slug        text PRIMARY KEY,               -- immutable, normalized lowercase ^[a-z0-9][a-z0-9_-]*$
  name        text NOT NULL,                  -- mutable human display name
  brief       text NOT NULL DEFAULT '',       -- optional project context frozen into new threads
  archived_at timestamptz,                    -- NULL = active; reversible soft-hide from pickers
  deleted_at  timestamptz,                    -- NULL = live; non-NULL = permanently deleted (reserves slug)
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX project_active
  ON project (archived_at, lower(name))
  WHERE deleted_at IS NULL;

ALTER TABLE workspace
  ADD COLUMN project_slug text REFERENCES project(slug) ON DELETE SET NULL;

CREATE INDEX workspace_project
  ON workspace (project_slug);

CREATE UNIQUE INDEX workspace_project_live
  ON workspace (project_slug)
  WHERE kind = 'project' AND deleted_at IS NULL;

ALTER TABLE thread
  ADD COLUMN project_slug text REFERENCES project(slug) ON DELETE SET NULL,
  ADD COLUMN read_only    boolean NOT NULL DEFAULT false;

CREATE INDEX thread_project
  ON thread (project_slug)
  WHERE project_slug IS NOT NULL;
```

- **`slug` is the primary key and is immutable.** Normalizing to lowercase on
  write guarantees case-insensitive uniqueness via the PK itself and makes
  `slug` a safe, rename-proof key for workspace paths (`projects/<slug>`) and
  plugin data partitions.
- **`name` is mutable** for human-friendly display in the UI.
- **`project.archived_at`** is the reversible soft-hide: archived projects drop
  out of the compose-new picker while keeping their workspace and existing
  threads intact and usable.
- **`project.deleted_at`** is the permanent soft-delete tombstone: deleted
  projects are excluded from all active/archived listings and pickers, while
  keeping the `slug` permanently reserved so recreating a deleted slug can
  neither collide with a pending `projects/<slug>` workspace tombstone nor
  silently inherit old plugin data partitioned under that slug. It also
  preserves `thread.project_slug` as display provenance on read-only threads.
- **`thread.project_slug`** is nullable (one-off threads without a project stay
  frictionless) and **frozen at creation** (like `bot_id`, `workspace_root`,
  `workspace_net`).
- **`thread.read_only`** defaults to `false`; set to `true` when a thread's
  owning project is deleted so the thread stays permanently archived and cannot
  be restored.

### 2. Shared Project Workspace (replaces local `"workspace"`)

- **Local target name stays `"workspace"`.** Consistent with
  `workspace_mode = 'bot'` (which already backs `"workspace"` with a shared
  `bots/<bot_id>` directory), project threads keep the single local target
  `"workspace"`. No second local target, no sandbox bind-mounts into existing
  workspaces, no tool-schema or bot-prompt churn, and zero KV-cache impact.
- **Override rule:** When a thread is created with `project_slug = Some(slug)`
  and env tools are present in its frozen toolset:
  - `thread.workspace_id` binds to the project's shared workspace row
    (`kind = 'project'`, `rel_path = 'projects/' <> slug`), overriding the
    creating bot's `workspace_mode` (`thread` or `bot`).
  - `store.WorkspaceKind` gains a `ProjectWorkspace` variant (encoding/decoding
    `'project'`), with unit and GC tests covering its ref/tombstone lifecycle.
  - Provisioned lazily and idempotently via `store.ensure_project_workspace`
    (the exact two-statement READ COMMITTED pattern used by
    `store.ensure_bot_workspace`: `insert_project_workspace` ON CONFLICT DO
    NOTHING followed by `get_project_workspace`).
  - Each thread still gets its own isolated ephemeral `tmp_workspace_id`
    (`tmp/<thread_id>`).
- **Frozen brief:** If `project.brief` is non-empty at thread creation, it is
  appended to the thread's frozen `system_prompt` (e.g.
  `\n\n## Project: <name> (<slug>)\n\n<brief>`). Editing `project.brief` later
  affects new threads only, preserving KV-cache byte-stability on existing
  threads.
- **Bot channel inheritance (`create_dm`):** When a thread in project `slug`
  invokes `bot_message`, the spawned DM channel automatically inherits
  `project_slug = Some(slug)`, binds `workspace_id` to `projects/<slug>`, and
  freezes the same project brief into its `system_prompt`. Collaborating bots
  immediately share files and plugin partitions.

### 3. Project Deletion → Archive & Force Read-Only

Deleting a project is allowed even when it has threads, with a
persistence-first transaction:

1. **Archive & lock threads:** A recursive CTE over `parent_thread_id` starting
   from all threads with `project_slug = $1` sets:
   - `archived_at = coalesce(archived_at, now())`
   - `pinned = false`
   - `read_only = true`
   - `workspace_id = null`
   and returns the affected thread IDs.
2. **Tombstone project workspace:** Updates the project's live `workspace` row
   (`kind = 'project'`, `project_slug = $1`, `deleted_at IS NULL`) to
   `deleted_at = now()`, `project_slug = null`, returning `(id, root, rel_path)`
   for guarded disk GC.
3. **Soft-delete the `project` row** (`UPDATE project SET deleted_at = now(),
   updated_at = now() WHERE slug = $1 AND deleted_at IS NULL`), permanently
   reserving the slug so it cannot be recreated while a workspace tombstone or
   partitioned plugin data exists, while keeping `thread.project_slug` intact
   as display provenance on the archived read-only threads.
4. **Sync in-memory state & cancel in-flight workers:** `project_registry`
   notifies `thread_registry` with the affected thread IDs; `thread_registry`
   updates live + dormant `ThreadMeta` (`archived = True`, `pinned = False`,
   `read_only = True`), notifies live actors via the existing bounded
   `try_send` `SetArchived(True)` path, and cancels/collects any in-flight turn
   worker PIDs on those threads.
5. **Enforce read-only on Restore:** Both `thread_registry.restore` (pre-check
   returning `RestoreReadOnly`) and `unarchive.sql` (`AND NOT read_only`)
   refuse to unarchive any `read_only` thread. Because archived threads already
   refuse human Sends, `bot_message` deliveries, and manual compaction, these
   threads remain permanently readable history.
6. **Disk GC:** Pass the collected worker PIDs into the existing
   `gc.cleanup_async_after(..., worker_pids)` path so `projects/<slug>` is
   removed only after in-flight workers exit (with boot sweep retry on crash or
   transient filesystem errors).

### 4. Plugin `CallContext` (Compiled-In Plugins)

Open a clean per-call context seam in `src/nexus/tools/tool_provider.gleam`
(leaf module, no import cycles):

```gleam
pub type ProjectContext {
  ProjectContext(slug: String, name: String)
}

pub type CallContext {
  CallContext(
    project: Option(ProjectContext),
    thread_id: Option(String),
    bot_id: Option(String),
  )
}
```

- `tools.ToolCtx` gains `call_context: tool_provider.CallContext`, injected by
  `thread_registry`'s per-thread runner wrapper (alongside `delivery` and
  `environment`).
- `tool_provider.Msg.Call` carries `ctx: CallContext`; `tool_provider.run` and
  `tool_provider.run_remote` pass it through.
- `src/nexus/tools/plugin.gleam` threads `ctx` through both its `ToolSpec`
  adapter and its tier-1 SDK worker dispatch.
- Tier-1 `Plugin.call` changes from `fn(String, String) -> Result(String, String)`
  to `fn(CallContext, String, String) -> Result(String, String)`.
- Existing compiled-in plugins (`plugin_example`, `plugin_searxng`,
  `plugin_exa`), `mcp_adapter`, and `src/nexus/node/adapter.gleam` accept and
  ignore `_ctx` in v1.
- Plugins that partition data key off `ctx.project` → `slug` (`None` = global /
  unassigned thread).

### 5. Registry, Supervision, & UI

- **`project_registry` actor** (`src/nexus/project_registry.gleam`):
  - Placed in the `OneForAll` root supervisor in `src/nexus/boot.gleam` right
    alongside `bot_registry` (after `store`, before `thread_registry`).
  - Operations: `list`, `get`, `create`, `update` (name + brief), `archive`,
    `restore`, `delete` (running the persistence-first cascade and notifying
    `thread_registry`).
  - Slug validation: lowercase `^[a-z0-9][a-z0-9_-]*$`, length bounded (e.g.
    1–64 chars), rejecting reserved/path-unsafe names.
- **Lustre UI** (`src/nexus/ui.gleam`, `src/nexus/ui/settings.gleam`):
  - **Settings → Projects tab:** Create project (name + auto-suggested
    immutable slug + brief), edit name/brief, archive/restore, delete (with
    confirmation explaining that threads will be archived read-only and the
    shared workspace deleted).
  - **Sidebar:** Project filter/switcher (`All`, `No project`, or a specific
    project) and subtle project badge on thread rows / thread header.
  - **Compose-new:** Optional project picker beside the bot picker (defaulting
    to the active sidebar project filter when one is selected).
  - **Read-only threads:** Hide the Restore button on `read_only` archived
    threads and show a muted "Read-only (project deleted)" indicator.

---

## Phased implementation plan

### Phase 1 — Schema, Store, & `project_registry`
- Add `sql/migrations/0013_projects.sql`.
- Add SQL queries under `src/nexus/store/sql/` (`list_projects.sql`,
  `get_project.sql`, `insert_project.sql`, `update_project.sql`,
  `archive_project.sql`, `unarchive_project.sql`, `delete_project.sql`,
  `insert_project_workspace.sql`, `get_project_workspace.sql`,
  `tombstone_project_workspace.sql`, `archive_project_threads.sql`), update
  `unarchive.sql` (`and not read_only`), and regenerate `sql.gleam` via
  `gleam run -m squirrel`.
- Add `src/nexus/project.gleam` (types + slug/name/brief validation).
- Add `ProjectWorkspace` to `store.WorkspaceKind` (encoder/decoder + ref/GC
  tests) and extend `src/nexus/store.gleam`, `src/nexus/store/persist.gleam`,
  and `test/store_mock.gleam`.
- Add `src/nexus/project_registry.gleam` and wire into `src/nexus/boot.gleam`.
- Offline tests: `test/project_test.gleam`, `test/project_registry_test.gleam`,
  migration tests in `test/migrate_test.gleam`.

### Phase 2 — Thread Integration, Shared Workspace, & Delete Cascade
- Extend `thread.ThreadMeta`, `thread_registry.NewThread`, `insert_thread.sql`,
  `get_thread.sql`, and `list_summaries.sql` with `project_slug` and
  `read_only`.
- Update `thread_create.create_thread_from_bot` to accept optional
  `project_slug`, resolve the active project via `project_registry`, append
  non-empty `brief` to the frozen `system_prompt`, and pass `project_slug` to
  `thread_registry.create`.
- Update `thread_registry` workspace allocation to bind `projects/<slug>` via
  `store.ensure_project_workspace` when `project_slug` is `Some` (keeping local
  target `"workspace"` and ephemeral `tmp/<thread_id>`).
- Propagate `project_slug`, project workspace, and frozen project brief in
  `create_dm`.
- Wire `project_registry` soft-delete → `thread_registry.notify_project_deleted`
  (archiving threads, setting `read_only`, cancelling/collecting in-flight
  worker PIDs) → `gc.cleanup_async_after(..., worker_pids)`; refuse `Restore`
  on `read_only` threads.
- Offline tests in `test/thread_test.gleam` and
  `test/thread_registry_test.gleam`.

### Phase 3 — Plugin `CallContext` Seam
- Add `ProjectContext` and `CallContext` to `src/nexus/tools/tool_provider.gleam`
  and thread through `Msg.Call`, `run`, `run_remote`, `Plugin.call`,
  `src/nexus/tools/plugin.gleam`'s `ToolSpec` adapter + SDK worker, and
  `tools.ToolCtx`.
- Inject `CallContext` in `thread_registry`'s per-thread runner wrapper
  (resolving project display name from `project_registry` or carrying
  `(slug, name)` on the thread actor).
- Update `plugin_example`, `plugin_searxng`, `plugin_exa`, `mcp_adapter`, and
  `src/nexus/node/adapter.gleam` (ignoring `_ctx` in v1).
- Offline tests in `test/tool_provider_test.gleam` / `test/plugin_test.gleam`
  verifying project context delivery on root threads, inherited DM channels,
  and `None` on unassigned threads.

### Phase 4 — Lustre UI (Sidebar, Compose-New, & Settings → Projects)
- Add Settings → Projects tab in `src/nexus/ui/settings.gleam` (create, edit
  name/brief, archive/restore, delete with confirmation).
- Add sidebar project filter + thread project badge + compose-new project
  picker in `src/nexus/ui.gleam`.
- Render read-only state cleanly on project-deleted archived threads (no
  Restore button).
- Update `test/ui_test.gleam` and document project invariants in `AGENTS.md`.
