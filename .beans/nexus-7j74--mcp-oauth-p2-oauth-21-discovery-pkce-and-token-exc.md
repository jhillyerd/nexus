---
# nexus-7j74
title: 'MCP OAuth P2: OAuth 2.1 discovery, PKCE, and token exchange (mcp_oauth)'
status: todo
type: task
priority: normal
created_at: 2026-12-14T20:57:34Z
updated_at: 2026-12-14T20:57:34Z
parent: nexus-pt1s
---

Implement Phase 2 of docs/plans/mcp-oauth.md:

- [ ] Evaluate flwr_oauth2 compatibility with gleam.toml (gleam_http >= 4.3, gleam_json >= 3.1, gleam_crypto >= 1.6); adopt if clean or implement pure codecs directly on gleam_crypto + gleam_http + gleam_json
- [ ] Implement src/nexus/tools/mcp_oauth.gleam over an injectable HttpClient seam:
  - RFC 9728 Protected Resource Metadata discovery (WWW-Authenticate resource_metadata + path-inserted & root .well-known fallback)
  - RFC 8414 Authorization Server Metadata discovery
  - PKCE S256 verifier/challenge generation and authorization URL builder (including RFC 8707 resource parameter)
  - Client ID resolution: manual override -> CIMD URL -> RFC 7591 Dynamic Client Registration
  - Authorization code exchange and refresh_token exchange with bounded response reads and URL validation
- [ ] Add comprehensive offline unit tests (test/mcp_oauth_test.gleam) covering Home Assistant IndieAuth-style metadata, standard RFC 9728/8414/7591, and error/SSRF cases
