---
# nexus-rbp3
title: 'MCP HTTP P3: mcp_registry HTTP validation, encrypted headers, and lifecycle'
status: todo
type: task
priority: normal
created_at: 2026-12-13T18:50:53Z
updated_at: 2026-12-13T18:50:53Z
parent: nexus-mvo7
blocked_by:
    - nexus-2ort
---

Support HTTP MCP servers in `src/nexus/tools/mcp_registry.gleam` with validation, AES-256-GCM header encryption, masked metadata, and dynamic actor lifecycle (see #258).

- [ ] Extend `McpServerInfo`, `AddParams`, and `UpdateParams` in `mcp_registry.gleam` to represent stdio vs HTTP transport (including `url` and masked `configured_header_names`, `header_updates`, `clear_headers` — never returning plaintext header values)
- [ ] Add HTTP config validation:
  - URL validation via `net.validate_url(url, True)` (require `http`/`https` + host, allow private/localhost for self-hosted MCP servers, reject NUL/control chars)
  - Header name/value validation (RFC 9110 token names, reject CR/LF/NUL, reject reserved/transport-managed headers such as `content-type`, `accept`, `content-length`, `host`, `mcp-session-id`, `mcp-protocol-version`)
  - Timeout floor validation matching stdio servers
- [ ] Encrypt/decrypt `headers_encrypted` via `crypto.encrypt` / `crypto.decrypt` (AAD `"mcp_server:" <> name`, `NULL` when empty), supporting partial merge/clear updates identical to `env_encrypted` and preserving disabled-row skip at boot
- [ ] Reconcile boot load, `Add`, `Update` (including switching transport if allowed, clearing the unused secret column), `SetEnabled`, and `Delete` with `mcp_sup` and `ForeignServers` projection
- [ ] Add offline tests in `test/mcp_registry_test.gleam` covering HTTP add/update/toggle/delete, URL & header validation failures, header encryption/merge/clear, secret non-leakage in `McpServerInfo`/errors, and boot decryption error degradation
