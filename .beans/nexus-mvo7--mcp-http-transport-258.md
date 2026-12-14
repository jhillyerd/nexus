---
# nexus-mvo7
title: MCP HTTP transport (#258)
status: completed
type: epic
priority: normal
created_at: 2026-12-13T18:50:33Z
updated_at: 2026-12-14T01:05:55Z
---

Add MCP Streamable HTTP transport (MCP 2025-06-18) alongside stdio for DB-backed MCP servers (GitHub issue #258).

Note on evolution since #258 was opened: `NEXUS_MCP_SERVERS_JSON` was removed in `plugin-config.md` Phase 4 (`nexus-a20g`) when MCP servers moved to Postgres (`mcp_server` table) and Settings → MCP. HTTP MCP servers therefore live on the same Postgres + encrypted-secrets + `mcp_registry` + Settings → MCP model, reusing `mcp_adapter`'s `Transport` seam.

Scope:
- Schema migration (`0011_mcp_http_transport.sql`) adding transport kind (`stdio` | `http`), `url`, and AES-256-GCM encrypted `headers_encrypted` to `mcp_server`
- Streamable HTTP client transport (POST JSON-RPC, `application/json` and `text/event-stream` SSE responses, `MCP-Protocol-Version` and `Mcp-Session-Id` headers, bounded `max_frame_bytes` reads, `DELETE` session teardown) wired into `mcp_adapter`
- `mcp_registry` URL/header validation, encrypted header merge/clear, masked `configured_header_names` metadata, and lifecycle
- Settings → MCP UI transport picker, URL input, and masked HTTP headers editor
- Live-server e2e coverage and documentation updates

## Summary of Changes

All five phases of MCP Streamable HTTP transport (#258) are complete:
- P1 (nexus-dntd): schema migration `0011_mcp_http_transport.sql`, store queries, and `McpServer` transport types
- P2 (nexus-2ort): `src/nexus/tools/mcp_http.gleam` Streamable HTTP client transport (MCP 2025-06-18) wired into `mcp_adapter`
- P3 (nexus-rbp3): `mcp_registry` URL/header validation, AES-256-GCM encrypted headers, masked metadata, and dynamic lifecycle
- P4 (nexus-w0vv): Settings → MCP UI transport selector (`Stdio` / `HTTP`), endpoint URL, masked HTTP headers editor, transport badges, and offline UI tests
- P5 (nexus-nw45): live-server e2e mock HTTP MCP server & browser test (JSON + SSE tool calls, masked headers, `DELETE` teardown) and docs updates
