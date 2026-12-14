---
# nexus-untm
title: 'MCP OAuth P6: offline loopback mock-server e2e test and Home Assistant setup docs'
status: todo
type: task
priority: normal
created_at: 2026-12-14T20:57:58Z
updated_at: 2026-12-14T22:28:01Z
parent: nexus-pt1s
blocked_by:
    - nexus-z77f
---

Implement Phase 6 of docs/plans/mcp-oauth.md:

- [ ] Add offline e2e test (loopback-only mock server, no external network, matching docs/plans/mcp-oauth.md P6) covering: 401 discovery -> CIMD/PKCE browser callback -> tool call -> short-lived token expiry + automatic refresh -> revoked refresh token -> NeedsAuth -> reconnect
- [ ] Document MCP OAuth 2.1 setup (including NEXUS_PUBLIC_URL and Home Assistant /api/mcp/assist) in docs/
- [ ] Move docs/plans/mcp-oauth.md to docs/plans/completed/mcp-oauth.md with any as-built deltas
