---
# nexus-mktn
title: 'MCP OAuth P4: Mist HTTP OAuth routes and Client ID Metadata Document (web.gleam)'
status: completed
type: task
priority: normal
created_at: 2026-12-14T20:57:48Z
updated_at: 2026-12-17T03:26:53Z
parent: nexus-pt1s
blocked_by:
    - nexus-edyu
---

Implement Phase 4 of docs/plans/mcp-oauth.md:

- [x] Add public GET /oauth/client.json route serving the Client ID Metadata Document (using NEXUS_PUBLIC_URL when set; fail closed when unset — never trust request Host/scheme, see docs/plans/mcp-oauth.md §3)
- [x] Add bounded TTL pending-auth state actor (10-min expiry, single-use state bound to server_name, admin user_id, code_verifier, redirect_uri, resource_url, token_endpoint, client_id/secret)
- [x] Add admin-only GET /mcp/<name>/oauth/start route (extend protected_browser with admin role check; fail closed if NEXUS_PUBLIC_URL is unset; discovery -> PKCE + state -> 303 redirect to authorization_endpoint)
- [x] Add admin-only GET /mcp/oauth/callback route (verify admin session + matching user_id + single-use state -> exchange code -> mcp_registry.complete_oauth -> 303 redirect back to Settings -> MCP)
- [x] Update requires_auth in src/nexus/web.gleam and add offline web_test coverage (happy path, state mismatch/replay, wrong user, non-admin forbidden, expired state)

## Summary of Changes

- Added `src/nexus/tools/mcp_oauth_state.gleam` implementing a pure bounded TTL pending-auth state store (`default_ttl_s = 600`, `default_max_entries = 256`, single-use `consume` burning matched entries on expiry/mismatch) and OTP actor wrapper.
- Extended `protected_browser` in `src/nexus/web.gleam` with `RequiredPerm` (`NeedRead` for `/` and `/threads/<id>`, `NeedAdmin` for MCP OAuth routes) and added `handler_with_oauth_options` for offline testability.
- Implemented `GET /oauth/client.json` (public CIMD from `NEXUS_PUBLIC_URL`, failing closed with `503` when unset/invalid and never trusting `Host`), `GET /mcp/<name>/oauth/start` (admin-only, discovery/cached endpoints, PKCE `S256`, `303` with `cache-control: no-store`), and `GET /mcp/oauth/callback` (admin-only, single-use state + user + redirect origin validation, code exchange, `mcp_registry.complete_oauth`, `303` to `/?settings=mcp`).
- Added `auth_page.oauth_error_html` for escaped Pico-styled browser error pages and updated `web.requires_auth`.
- Added 10 offline tests across `test/mcp_oauth_state_test.gleam`, `test/web_test.gleam`, and `test/web_routes_test.gleam` covering CIMD, fail-closed unset `NEXUS_PUBLIC_URL`, happy path, PKCE verifier matching, replay/mismatch, wrong user, non-admin forbidden, unauthenticated redirect, expired state, and XSS-escaped AS error callbacks.
- Verified `gleam format --check src test`, `gleam build --warnings-as-errors`, and `gleam test` (1423/1423 passed).
