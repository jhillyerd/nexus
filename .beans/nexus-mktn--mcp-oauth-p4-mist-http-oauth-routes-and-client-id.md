---
# nexus-mktn
title: 'MCP OAuth P4: Mist HTTP OAuth routes and Client ID Metadata Document (web.gleam)'
status: todo
type: task
priority: normal
created_at: 2026-12-14T20:57:48Z
updated_at: 2026-12-14T22:28:01Z
parent: nexus-pt1s
blocked_by:
    - nexus-edyu
---

Implement Phase 4 of docs/plans/mcp-oauth.md:

- [ ] Add public GET /oauth/client.json route serving the Client ID Metadata Document (using NEXUS_PUBLIC_URL when set; fail closed when unset — never trust request Host/scheme, see docs/plans/mcp-oauth.md §3)
- [ ] Add bounded TTL pending-auth state actor (10-min expiry, single-use state bound to server_name, admin user_id, code_verifier, redirect_uri, resource_url, token_endpoint, client_id/secret)
- [ ] Add admin-only GET /mcp/<name>/oauth/start route (extend protected_browser with admin role check; fail closed if NEXUS_PUBLIC_URL is unset; discovery -> PKCE + state -> 303 redirect to authorization_endpoint)
- [ ] Add admin-only GET /mcp/oauth/callback route (verify admin session + matching user_id + single-use state -> exchange code -> mcp_registry.complete_oauth -> 303 redirect back to Settings -> MCP)
- [ ] Update requires_auth in src/nexus/web.gleam and add offline web_test coverage (happy path, state mismatch/replay, wrong user, non-admin forbidden, expired state)
