---
# nexus-py1w
title: 'MCP OAuth P1: schema migration, store queries, and mcp_server_oauth persistence'
status: todo
type: task
priority: normal
created_at: 2026-12-14T20:57:34Z
updated_at: 2026-12-14T20:57:34Z
parent: nexus-pt1s
---

Implement Phase 1 of docs/plans/mcp-oauth.md:

- [ ] Add sql/migrations/0012_mcp_oauth.sql adding auth_mode ('headers' | 'oauth') to mcp_server and singular child table mcp_server_oauth (ON DELETE CASCADE, timestamptz token_expires_at, AES-256-GCM secrets_encrypted)
- [ ] Add src/nexus/store/sql/{get,upsert,delete}_mcp_server_oauth.sql and update list_mcp_servers.sql + upsert_mcp_server.sql for auth_mode
- [ ] Apply migration against local Postgres and regenerate src/nexus/store/sql.gleam via squirrel
- [ ] Wire StoredMcpServerOAuth methods into src/nexus/store.gleam and test/store_mock.gleam
- [ ] Update test/migrate_test.gleam and verify gleam test + gleam format --check
