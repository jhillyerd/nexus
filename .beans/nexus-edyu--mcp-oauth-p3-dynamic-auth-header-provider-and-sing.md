---
# nexus-edyu
title: 'MCP OAuth P3: dynamic auth header provider and single-flight refresh (mcp_http + mcp_registry)'
status: completed
type: task
priority: normal
created_at: 2026-12-14T20:57:40Z
updated_at: 2026-12-17T00:34:07Z
parent: nexus-pt1s
blocked_by:
    - nexus-py1w
    - nexus-7j74
---

Implement Phase 3 of docs/plans/mcp-oauth.md:

- [x] Extend src/nexus/tools/mcp_http.gleam with optional dynamic auth_provider callback (force_refresh -> Result(bearer, reason)) alongside static headers, plus reactive single-retry on HTTP 401
- [x] Add NeedsAuth variant to mcp_registry.ServerStatus and masked OAuth metadata on McpServerInfo / TransportInfo (never exposing tokens or client_secret)
- [x] Implement AES-256-GCM encryption/decryption for mcp_server_oauth (AAD = 'mcp_server_oauth:' <> name)
- [x] Implement single-flight per-server token refresh in mcp_registry (proactive at expires_at - 60s, reactive on 401, atomic persistence of rotated tokens, transition to NeedsAuth on invalid_grant)
- [x] Add complete_oauth and disconnect_oauth registry operations and keep enabled NeedsAuth servers mounted in ForeignServers so frozen threads hydrate with an honest tool error
- [x] Add offline unit tests for mcp_http 401 retry and mcp_registry single-flight refresh / NeedsAuth transitions

- [x] Delete the child `mcp_server_oauth` row via `store.delete_mcp_server_oauth` when switching an HTTP OAuth server to `stdio` or switching `auth_mode` from `'oauth'` back to `'headers'`, so encrypted OAuth credentials never outlive OAuth mode (from P1 review)

## Summary of Changes

- Extended `mcp.McpTransport.Http`, `mcp_http`, and `mcp_adapter` with optional dynamic `auth_provider: Option(fn(Bool) -> Result(String, String))`, injecting `Authorization: Bearer <token>` on POST/DELETE (stripping any static `Authorization` header) and retrying once on HTTP 401 via `auth_provider(True)`.
- Added `mcp_adapter.start_degraded` so enabled `NeedsAuth` OAuth servers stay registered and mounted in `ForeignServers` without contacting the remote server, surfacing an honest tool error for frozen threads.
- Extended `mcp_registry` with `ServerStatus.NeedsAuth`, `HttpAuthMode`, masked `OAuthInfo` on `HttpInfo` (never exposing tokens or `client_secret`), AES-256-GCM encryption/decryption for `mcp_server_oauth` (`AAD = "mcp_server_oauth:" <> name`), `complete_oauth`, `disconnect_oauth`, and `get_oauth_start_config`.
- Implemented an owned deadlock-free single-flight `oauth_manager` actor in `mcp_registry` that coalesces concurrent proactive (`now >= token_expires_at - 60`) and reactive (401) refreshes per server, encrypts and persists rotated tokens before replying to waiters, transitions to `NeedsAuth` on `invalid_grant`, and preserves tokens on transient errors.
- Deleted the child `mcp_server_oauth` row via `store.delete_mcp_server_oauth` when switching an HTTP OAuth server to `stdio` or switching `auth_mode` from `oauth` back to `headers`.
- Added 7 new offline unit tests across `test/mcp_test.gleam` and `test/mcp_registry_test.gleam` covering `mcp_http` dynamic bearer + 401 single retry, single-flight coalescing, `invalid_grant` vs transient refresh errors, mode/transport switch cleanup, and boot hydration.
- Verified `gleam format --check src test`, `gleam build --warnings-as-errors`, and `gleam test` (1413/1413 passed).
