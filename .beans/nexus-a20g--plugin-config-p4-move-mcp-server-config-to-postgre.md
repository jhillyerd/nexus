---
# nexus-a20g
title: 'Plugin config P4: move MCP server config to Postgres and Settings UI'
status: todo
type: task
priority: low
created_at: 2026-12-06T20:01:53Z
updated_at: 2026-12-06T20:18:57Z
parent: nexus-8h7r
blocked_by:
    - nexus-92fi
---

Follow-up phase of docs/plans/plugin-config.md:

- [ ] Add mcp_server table with encrypted env/auth secrets via crypto.gleam
- [ ] Add mcp_registry with dynamic mcp_sup actor lifecycle (start/restart/stop without restart), preserving the stdio child-environment allowlist (#126 — explicitly unset inherited vars and test that DATABASE_URL and NEXUS_ENCRYPTION_KEY never leak)
- [ ] Add MCP tab in Settings UI for live MCP server management
- [ ] Remove NEXUS_MCP_SERVERS_JSON env var
