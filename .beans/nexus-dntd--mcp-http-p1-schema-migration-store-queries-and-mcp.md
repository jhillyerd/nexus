---
# nexus-dntd
title: 'MCP HTTP P1: schema migration, store queries, and McpServer transport types'
status: completed
type: task
priority: normal
created_at: 2026-12-13T18:50:39Z
updated_at: 2026-12-13T19:20:13Z
parent: nexus-mvo7
---

Extend Postgres persistence and core MCP types to represent both `stdio` and `http` MCP servers (see #258).

- [ ] Add sequential migration `sql/migrations/0011_mcp_http_transport.sql` extending `mcp_server` with `transport` (`text NOT NULL DEFAULT 'stdio'` with check constraint `transport IN ('stdio', 'http')`), `url` (`text`), and `headers_encrypted` (`bytea`), plus relaxing `command` to nullable with a check constraint enforcing stdio vs http required columns (unquoted-safe singular names, `timestamptz` unchanged)
- [ ] Update `src/nexus/store/sql/list_mcp_servers.sql` and `src/nexus/store/sql/upsert_mcp_server.sql`, apply migration locally, and regenerate `src/nexus/store/sql.gleam` via `gleam run -m squirrel`
- [ ] Extend `StoredMcpServer` in `src/nexus/store.gleam`, `src/nexus/store/persist.gleam`, and `test/store_mock.gleam` to carry transport, url, and `headers_encrypted` (ciphertext bytes only)
- [ ] Refactor `mcp.McpServer` in `src/nexus/tools/mcp.gleam` to hold a `McpTransport` union (`Stdio(command, args, env)` | `Http(url, headers)`) and update callers cleanly
- [x] Update and expand offline persistence tests in `test/store_mcp_test.gleam` and verify `gleam test` + `squirrel check` + `gleam format --check src test`


## Summary of Changes

- Added `sql/migrations/0011_mcp_http_transport.sql` adding `transport` (`text NOT NULL DEFAULT 'stdio'` with `IN ('stdio', 'http')` check), `url` (`text`), and `headers_encrypted` (`bytea`), relaxing `command` to nullable, and enforcing stdio vs HTTP required/exclusive columns via `mcp_server_transport_columns_check`.
- Updated `src/nexus/store/sql/list_mcp_servers.sql` and `src/nexus/store/sql/upsert_mcp_server.sql`, applied migration locally, and regenerated `src/nexus/store/sql.gleam` via `squirrel`.
- Extended `store.StoredMcpServer` (`transport`, nullable `command`, nullable `url`, nullable `headers_encrypted`) and updated `src/nexus/store/persist.gleam` (`store_mock` preserves all fields via record update).
- Refactored `mcp.McpServer` to carry `transport: McpTransport` (`Stdio(command, args, env)` | `Http(url, headers)`) and updated `mcp_adapter`, `mcp_registry`, and tests cleanly.
- Expanded `test/store_mcp_test.gleam` with HTTP transport, encrypted headers round-trip, secret clearing, and transport-switch coverage; verified `gleam test` (1367 passed), `squirrel check`, and `gleam format --check src test`.
