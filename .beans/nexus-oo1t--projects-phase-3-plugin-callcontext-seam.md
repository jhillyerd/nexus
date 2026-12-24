---
# nexus-oo1t
title: 'Projects Phase 3: Plugin CallContext seam'
status: todo
type: feature
created_at: 2026-12-24T18:38:09Z
updated_at: 2026-12-24T18:38:09Z
parent: nexus-ul0u
blocked_by:
    - nexus-smpt
---

Implement docs/plans/projects.md Phase 3: add ProjectContext(slug, name) and CallContext(project, thread_id, bot_id) in tool_provider.gleam, thread through ToolCtx, tool_provider.Msg.Call, tool_provider.run, and tier-1 Plugin.call; update compiled-in plugins and mcp_adapter; add offline unit tests for root threads, inherited DM channels, and unassigned threads.
