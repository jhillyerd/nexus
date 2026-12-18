---
# nexus-untm
title: 'MCP OAuth P6: offline loopback mock-server e2e test and Home Assistant setup docs'
status: completed
type: task
priority: normal
created_at: 2026-12-14T20:57:58Z
updated_at: 2026-12-17T20:30:44Z
parent: nexus-pt1s
blocked_by:
    - nexus-z77f
---

Implement Phase 6 of docs/plans/mcp-oauth.md:

- [x] Add offline e2e test (loopback-only mock server, no external network, matching docs/plans/mcp-oauth.md P6) covering: 401 discovery -> CIMD/PKCE browser callback -> tool call -> short-lived token expiry + automatic refresh -> revoked refresh token -> NeedsAuth -> reconnect
- [x] Document MCP OAuth 2.1 setup (including NEXUS_PUBLIC_URL and Home Assistant /api/mcp/assist) in docs/
- [x] Move docs/plans/mcp-oauth.md to docs/plans/completed/mcp-oauth.md with any as-built deltas

## Summary of Changes

- Added `test/mcp_oauth_e2e_test.gleam` running two real loopback (`127.0.0.1:0`) Mist servers (mock OAuth 2.1 + Streamable HTTP MCP server and real Nexus handler + `mcp_registry` + `mcp_http`) covering public CIMD, 401 discovery, PKCE `S256` callback, tool call, short-lived token expiry + automatic proactive refresh, revoked refresh token -> `NeedsAuth`, and reconnect.
- Added `docs/mcp-oauth.md` documenting `NEXUS_PUBLIC_URL`, public `/oauth/client.json` CIMD, Home Assistant `/api/mcp/assist` setup, DCR/manual overrides, and token refresh/reconnect lifecycle, and updated `docs/configuration.md`.
- Moved `docs/plans/mcp-oauth.md` to `docs/plans/completed/mcp-oauth.md` with `status: completed` and as-built deltas.
