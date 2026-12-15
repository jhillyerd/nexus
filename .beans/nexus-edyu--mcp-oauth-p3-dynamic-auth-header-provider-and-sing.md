---
# nexus-edyu
title: 'MCP OAuth P3: dynamic auth header provider and single-flight refresh (mcp_http + mcp_registry)'
status: todo
type: task
priority: normal
created_at: 2026-12-14T20:57:40Z
updated_at: 2026-12-14T23:02:09Z
parent: nexus-pt1s
blocked_by:
    - nexus-py1w
    - nexus-7j74
---

Implement Phase 3 of docs/plans/mcp-oauth.md:

- [ ] Extend src/nexus/tools/mcp_http.gleam with optional dynamic auth_provider callback (force_refresh -> Result(bearer, reason)) alongside static headers, plus reactive single-retry on HTTP 401
- [ ] Add NeedsAuth variant to mcp_registry.ServerStatus and masked OAuth metadata on McpServerInfo / TransportInfo (never exposing tokens or client_secret)
- [ ] Implement AES-256-GCM encryption/decryption for mcp_server_oauth (AAD = 'mcp_server_oauth:' <> name)
- [ ] Implement single-flight per-server token refresh in mcp_registry (proactive at expires_at - 60s, reactive on 401, atomic persistence of rotated tokens, transition to NeedsAuth on invalid_grant)
- [ ] Add complete_oauth and disconnect_oauth registry operations and keep enabled NeedsAuth servers mounted in ForeignServers so frozen threads hydrate with an honest tool error
- [ ] Add offline unit tests for mcp_http 401 retry and mcp_registry single-flight refresh / NeedsAuth transitions

- [ ] Delete the child `mcp_server_oauth` row via `store.delete_mcp_server_oauth` when switching an HTTP OAuth server to `stdio` or switching `auth_mode` from `'oauth'` back to `'headers'`, so encrypted OAuth credentials never outlive OAuth mode (from P1 review)
