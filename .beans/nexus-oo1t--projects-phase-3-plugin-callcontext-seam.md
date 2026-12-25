---
# nexus-oo1t
title: 'Projects Phase 3: Plugin CallContext seam'
status: completed
type: feature
priority: normal
created_at: 2026-12-24T18:38:09Z
updated_at: 2026-12-25T02:52:18Z
parent: nexus-ul0u
blocked_by:
    - nexus-smpt
---

Implement docs/plans/projects.md Phase 3: add ProjectContext(slug, name) and CallContext(project, thread_id, bot_id) in tool_provider.gleam, thread through ToolCtx, tool_provider.Msg.Call, tool_provider.run, tool_provider.run_remote, tier-1 Plugin.call, and src/nexus/tools/plugin.gleam's ToolSpec adapter and SDK worker; update compiled-in plugins, mcp_adapter, and src/nexus/node/adapter.gleam (ignoring _ctx in v1); add offline unit tests for root threads, inherited DM channels, and unassigned threads.

## Summary of Changes

- Added `ProjectContext(slug, name)`, `CallContext(project, thread_id, bot_id)`, and `empty_call_context()` in `src/nexus/tools/tool_provider.gleam`, and threaded `ctx: CallContext` through `Msg.Call`, `run`, `run_remote`, and tier-1 `Plugin.call`.
- Extended `tools.ToolCtx` with `call_context` and forwarded it in `tools.foreign_spec` and `plugin.catalog_entries` / `plugin.handle` SDK worker dispatch.
- Updated `plugin_example`, `plugin_searxng`, `plugin_exa`, `mcp_adapter`, and `node/adapter` to accept (and ignore in v1) `_ctx`.
- Threaded `CallContext` through `loop.run`, `thread.TurnRunner`, and `thread_registry.call_context_toolset` (on create, lazy hydration, and live toolset refresh), resolving the active project's current display name from `project_registry` at turn start with fallback to `slug`.
- Added offline tests in `test/tool_provider_test.gleam`, `test/plugin_test.gleam`, and `test/project_threads_test.gleam` covering named/remote provider calls, tier-1 SDK + catalog specs, root project threads, project display-name renames, inherited DM channels, unassigned threads, and hydration.
- Verified `gleam format --check src test` and `gleam test` (1395 passed, 0 failures).
