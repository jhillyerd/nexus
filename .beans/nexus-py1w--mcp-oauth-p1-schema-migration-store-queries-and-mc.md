---
# nexus-py1w
title: 'MCP OAuth P1: schema migration, store queries, and mcp_server_oauth persistence'
status: completed
type: task
priority: normal
created_at: 2026-12-14T20:57:34Z
updated_at: 2026-12-14T22:51:05Z
parent: nexus-pt1s
---

Implement Phase 1 of docs/plans/mcp-oauth.md:

- [x] Add sql/migrations/0012_mcp_oauth.sql adding auth_mode ('headers' | 'oauth') to mcp_server and singular child table mcp_server_oauth (ON DELETE CASCADE, timestamptz token_expires_at, AES-256-GCM secrets_encrypted)
- [x] Add src/nexus/store/sql/{get,upsert,delete}_mcp_server_oauth.sql and update list_mcp_servers.sql + upsert_mcp_server.sql for auth_mode
- [x] Apply migration against local Postgres and regenerate src/nexus/store/sql.gleam via squirrel
- [x] Wire StoredMcpServerOAuth methods into src/nexus/store.gleam and test/store_mock.gleam
- [x] Update test/migrate_test.gleam and verify gleam test + gleam format --check

## Summary of Changes

- Added `sql/migrations/0012_mcp_oauth.sql` adding `mcp_server.auth_mode` (`'headers'` | `'oauth'`, with `mcp_server_auth_mode_transport_check`) and child table `mcp_server_oauth` (`ON DELETE CASCADE`, `timestamptz` `token_expires_at`/`updated_at`, `bytea` `secrets_encrypted`).
- Added `src/nexus/store/sql/{get,upsert,delete}_mcp_server_oauth.sql`, updated `list_mcp_servers.sql` and `upsert_mcp_server.sql` for `auth_mode`, applied the migration against local Postgres, and regenerated `src/nexus/store/sql.gleam` via `squirrel`.
- Added `StoredMcpServer.auth_mode`, `StoredMcpServerOAuth`, and `{get,upsert,delete}_mcp_server_oauth` across `src/nexus/store.gleam`, `src/nexus/store/persist.gleam`, `src/nexus/tools/mcp_registry.gleam`, and `test/store_mock.gleam` (including CHECK, FK, and ON DELETE CASCADE parity).
- Added `mcp_store_oauth_round_trip_and_cascade_test` (`test/store_mcp_test.gleam`), `mcp_servers_and_oauth` differential contract test (`src/nexus/store/contract.gleam`), and `0012_mcp_oauth.sql` check in `test/migrate_test.gleam`.
- Verified `gleam build --warnings-as-errors`, `squirrel check`, `nexus/store/verify` (13/13 passed against Postgres 17), `gleam test` (1380/1380 passed), and `gleam format --check src test`.
