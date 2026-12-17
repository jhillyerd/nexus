---
# nexus-7j74
title: 'MCP OAuth P2: OAuth 2.1 discovery, PKCE, and token exchange (mcp_oauth)'
status: completed
type: task
priority: normal
created_at: 2026-12-14T20:57:34Z
updated_at: 2026-12-16T21:47:57Z
parent: nexus-pt1s
---

Implement Phase 2 of docs/plans/mcp-oauth.md:

- [x] Evaluate flwr_oauth2 compatibility with gleam.toml (gleam_http >= 4.3, gleam_json >= 3.1, gleam_crypto >= 1.6); adopt if clean or implement pure codecs directly on gleam_crypto + gleam_http + gleam_json
- [x] Implement src/nexus/tools/mcp_oauth.gleam over an injectable HttpClient seam:
  - RFC 9728 Protected Resource Metadata discovery (WWW-Authenticate resource_metadata + path-inserted & root .well-known fallback)
  - RFC 8414 Authorization Server Metadata discovery
  - PKCE S256 verifier/challenge generation and authorization URL builder (including RFC 8707 resource parameter)
  - Client ID resolution: manual override -> CIMD URL -> RFC 7591 Dynamic Client Registration
  - Authorization code exchange and refresh_token exchange with bounded response reads and URL validation
- [x] Add comprehensive offline unit tests (test/mcp_oauth_test.gleam) covering Home Assistant IndieAuth-style metadata, standard RFC 9728/8414/7591, and error/SSRF cases

## Summary of Changes

- Evaluated `flwr_oauth2` 4.0.0: it pulls in `gleam_time` and does not cover MCP-specific RFC 9728 PRM, RFC 8707 `resource`, RFC 7591 DCR, or CIMD client resolution; implemented pure codecs directly on existing `gleam_crypto`, `gleam_http`, `gleam_json`, and `gleam/uri` with zero new dependencies.
- Added `src/nexus/tools/mcp_oauth.gleam` over an injectable `HttpClient` seam (plus `default_http_client()` backed by pull-paced hackney streaming with a 64 KiB cap and no auto-redirects):
  - Strict `validate_oauth_url` (`https://`, or `http://` loopback IP literals `127.0.0.0/8` / `::1` only, no userinfo/fragments/control chars).
  - RFC 9728 Protected Resource Metadata discovery (`WWW-Authenticate: Bearer resource_metadata` + path-inserted and root `.well-known` fallbacks) and RFC 8414 Authorization Server Metadata discovery (requiring PKCE `S256` when advertised).
  - PKCE `S256` verifier/challenge + `state` generation, CIMD document/URL helpers, and `build_authorization_url` with RFC 8707 `resource`.
  - Client ID resolution (`ManualClient` -> `CimdClient` -> `DcrClient` via RFC 7591) and `exchange_code` / `refresh_token` exchanges (`client_secret_post` when confidential, structured `InvalidGrant` / `OAuthServerError` error classification).
- Added 19 offline unit tests in `test/mcp_oauth_test.gleam` covering RFC 7636 Appendix B PKCE, SSRF/URL validation, CIMD JSON, Home Assistant IndieAuth-style discovery, RFC 9728/8414/7591 discovery, authorization URL encoding, token exchange/refresh, `invalid_grant`, and 64 KiB response-size caps.
- Verified `gleam format --check src test`, `gleam build --warnings-as-errors`, and `gleam test` (1399/1399 passed).
