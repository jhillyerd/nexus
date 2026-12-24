---
# nexus-oo1t
title: 'Projects Phase 3: Plugin CallContext seam'
status: todo
type: feature
priority: normal
created_at: 2026-12-24T18:38:09Z
updated_at: 2026-12-24T20:31:25Z
parent: nexus-ul0u
blocked_by:
    - nexus-smpt
---

Implement docs/plans/projects.md Phase 3: add ProjectContext(slug, name) and CallContext(project, thread_id, bot_id) in tool_provider.gleam, thread through ToolCtx, tool_provider.Msg.Call, tool_provider.run, tool_provider.run_remote, tier-1 Plugin.call, and src/nexus/tools/plugin.gleam's ToolSpec adapter and SDK worker; update compiled-in plugins, mcp_adapter, and src/nexus/node/adapter.gleam (ignoring _ctx in v1); add offline unit tests for root threads, inherited DM channels, and unassigned threads.
