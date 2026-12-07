---
# nexus-a20g
title: 'Plugin config P4: move MCP server config to Postgres and Settings UI'
status: completed
type: task
priority: low
created_at: 2026-12-06T20:01:53Z
updated_at: 2026-12-07T19:28:00Z
parent: nexus-8h7r
blocked_by:
    - nexus-92fi
---

Follow-up phase of docs/plans/plugin-config.md:

- [x] Add mcp_server table with encrypted env/auth secrets via crypto.gleam
- [x] Add mcp_registry with dynamic mcp_sup actor lifecycle (start/restart/stop without restart), preserving the stdio child-environment allowlist (#126 — explicitly unset inherited vars and test that DATABASE_URL and NEXUS_ENCRYPTION_KEY never leak)
- [x] Add MCP tab in Settings UI for live MCP server management
- [x] Remove NEXUS_MCP_SERVERS_JSON env var

## Summary of Changes

- Added `sql/migrations/0007_mcp_server.sql` (`mcp_server` table with AES-256-GCM encrypted `env_encrypted`, AAD `"mcp_server:" <> name`), SQL queries (`list_mcp_servers.sql`, `upsert_mcp_server.sql`, `delete_mcp_server.sql`), regenerated `src/nexus/store/sql.gleam`, and extended `store.gleam`, `persist.gleam`, and `store_mock.gleam`.
- Moved `McpServer` to `src/nexus/tools/mcp.gleam`, added graceful `mcp_adapter.stop` (selecting `self` in `mcp_adapter.initial`), and implemented `src/nexus/tools/mcp_registry.gleam` with dynamic `mcp_sup` (`factory_supervisor`), encrypted env merge/clear, concurrent boot `ListTools` probes with `Errored` fallback, and live `ForeignServer` updates.
- Rewired `boot.gleam`, `bot_registry` closures, `thread_registry` (`McpChanged` + disabled/unmounted MCP entry filtering on hydration and live refresh), `web.gleam`, `ui/runtime.gleam`, `ui.gleam`, and added `McpTab` (full CRUD, masked env keys with per-key clear, two-step delete, Bot tool picker refresh) in `src/nexus/ui/settings.gleam`.
- Removed `NEXUS_MCP_SERVERS_JSON` from `config.gleam` (failing boot loudly if set), `nix/module.nix`, and docs; added offline tests in `test/store_mcp_test.gleam`, `test/mcp_registry_test.gleam` (including `#126` `DATABASE_URL` and `NEXUS_ENCRYPTION_KEY` leak canary), and `test/ui_test.gleam`.
