---
# nexus-mvo7
title: MCP HTTP transport (#258)
status: todo
type: epic
priority: normal
created_at: 2026-12-13T18:50:33Z
updated_at: 2026-12-13T18:50:33Z
---

Add MCP Streamable HTTP transport (MCP 2025-06-18) alongside stdio for DB-backed MCP servers (GitHub issue #258).

Note on evolution since #258 was opened: `NEXUS_MCP_SERVERS_JSON` was removed in `plugin-config.md` Phase 4 (`nexus-a20g`) when MCP servers moved to Postgres (`mcp_server` table) and Settings → MCP. HTTP MCP servers therefore live on the same Postgres + encrypted-secrets + `mcp_registry` + Settings → MCP model, reusing `mcp_adapter`'s `Transport` seam.

Scope:
- Schema migration (`0011_mcp_http_transport.sql`) adding transport kind (`stdio` | `http`), `url`, and AES-256-GCM encrypted `headers_encrypted` to `mcp_server`
- Streamable HTTP client transport (POST JSON-RPC, `application/json` and `text/event-stream` SSE responses, `MCP-Protocol-Version` and `Mcp-Session-Id` headers, bounded `max_frame_bytes` reads, `DELETE` session teardown) wired into `mcp_adapter`
- `mcp_registry` URL/header validation, encrypted header merge/clear, masked `configured_header_names` metadata, and lifecycle
- Settings → MCP UI transport picker, URL input, and masked HTTP headers editor
- Live-server e2e coverage and documentation updates
