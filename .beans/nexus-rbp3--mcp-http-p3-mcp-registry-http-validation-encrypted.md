---
# nexus-rbp3
title: 'MCP HTTP P3: mcp_registry HTTP validation, encrypted headers, and lifecycle'
status: completed
type: task
priority: normal
created_at: 2026-12-13T18:50:53Z
updated_at: 2026-12-13T20:36:19Z
parent: nexus-mvo7
blocked_by:
    - nexus-2ort
---

Support HTTP MCP servers in `src/nexus/tools/mcp_registry.gleam` with validation, AES-256-GCM header encryption, masked metadata, and dynamic actor lifecycle (see #258).

- [x] Extend `McpServerInfo`, `AddParams`, and `UpdateParams` in `mcp_registry.gleam` to represent stdio vs HTTP transport (including `url` and masked `configured_header_names`, `header_updates`, `clear_headers` — never returning plaintext header values)
- [x] Add HTTP config validation:
  - URL validation via `net.validate_url(url, True)` (require `http`/`https` + host, allow private/localhost for self-hosted MCP servers, reject NUL/control chars)
  - Header name/value validation (RFC 9110 token names, reject CR/LF/NUL, reject reserved/transport-managed headers such as `content-type`, `accept`, `content-length`, `host`, `mcp-session-id`, `mcp-protocol-version`)
  - Timeout floor validation matching stdio servers
- [x] Encrypt/decrypt `headers_encrypted` via `crypto.encrypt` / `crypto.decrypt` (AAD `"mcp_server:" <> name`, `NULL` when empty), supporting partial merge/clear updates identical to `env_encrypted` and preserving disabled-row skip at boot
- [x] Reconcile boot load, `Add`, `Update` (including switching transport if allowed, clearing the unused secret column), `SetEnabled`, and `Delete` with `mcp_sup` and `ForeignServers` projection
- [x] Add offline tests in `test/mcp_registry_test.gleam` covering HTTP add/update/toggle/delete, URL & header validation failures, header encryption/merge/clear, secret non-leakage in `McpServerInfo`/errors, and boot decryption error degradation

## Summary of Changes

- Added tagged transport unions `TransportInfo` (`StdioInfo` | `HttpInfo`), `TransportAdd` (`AddStdio` | `AddHttp`), and `TransportUpdate` (`UpdateStdio` | `UpdateHttp`) on `McpServerInfo`, `AddParams`, and `UpdateParams` in `src/nexus/tools/mcp_registry.gleam`.
- Implemented HTTP validation (`validate_http_config`): `net.validate_url(url, True)` with control-char/whitespace rejection, RFC 9110 token header names, case-insensitive duplicate detection, shared `mcp_http.is_reserved_header` refusal, CR/LF/NUL/control-char header value rejection (never leaking secret values in errors), and timeout floor enforcement.
- Unified AES-256-GCM encryption/decryption (`AAD = "mcp_server:" <> name`, `None` when empty) for `headers_encrypted` with case-insensitive partial merge/clear updates, disabled-row boot skip, lazy masked name reads in `to_info`, and undecryptable-envelope recovery on disable.
- Reconciled boot hydration, `Add`, `Update` (including stdio ↔ HTTP transport switching clearing the unused secret column), `SetEnabled`, and `Delete` with `mcp_sup` and `ForeignServers`.
- Adapted `src/nexus/ui/settings.gleam` and `test/ui_test.gleam` to the new transport union types, and added comprehensive offline HTTP registry tests in `test/mcp_registry_test.gleam` (`gleam test`: 1378 passed, `gleam format --check src test` & `gleam check` clean).
