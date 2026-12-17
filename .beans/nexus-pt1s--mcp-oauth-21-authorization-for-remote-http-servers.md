---
# nexus-pt1s
title: MCP OAuth 2.1 authorization for remote HTTP servers
status: in-progress
type: epic
priority: normal
created_at: 2026-12-14T20:57:26Z
updated_at: 2026-12-17T20:12:55Z
---

Add OAuth 2.1 / MCP Authorization (MCP 2025-06-18 / 2025-11-25) for remote Streamable HTTP MCP servers such as Home Assistant's native mcp_server (/api/mcp/assist).

Design plan: docs/plans/mcp-oauth.md

Scope:
- P1: Schema migration (0012_mcp_oauth.sql), mcp_server_oauth table, store queries, and squirrel regen
- P2: OAuth 2.1 discovery (RFC 9728 / RFC 8414), PKCE S256, CIMD/DCR/manual client resolution, and token exchange (evaluate flwr_oauth2)
- P3: Dynamic auth header provider + single 401 retry in mcp_http and single-flight token refresh + NeedsAuth status in mcp_registry
- P4: Mist HTTP routes (GET /oauth/client.json, GET /mcp/<name>/oauth/start, GET /mcp/oauth/callback) and session-bound PKCE state store
- P5: Settings -> MCP UI auth mode selector, Connect/Reconnect/Disconnect controls, and NeedsAuth badge
- P6: End-to-end mock OAuth + Streamable HTTP MCP test and Home Assistant setup documentation
