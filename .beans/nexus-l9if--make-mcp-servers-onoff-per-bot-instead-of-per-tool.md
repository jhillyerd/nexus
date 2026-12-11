---
# nexus-l9if
title: Make MCP servers on/off per bot instead of per-tool selection
status: completed
type: feature
priority: normal
created_at: 2026-12-10T19:13:09Z
updated_at: 2026-12-10T19:31:16Z
---

MCP servers can expose dozens of tools each, and exposing only a subset can break server behavior while adding configuration noise. Replace per-tool MCP selection on bots with per-bot MCP server on/off toggles.

- [x] Add migration 0008_bot_mcp_servers.sql (bot.mcp_servers column + backfill from bot.tools) and regenerate squirrel SQL
- [x] Update bot domain, store, persist, contract, verify, and store_mock for mcp_servers
- [x] Update tools.catalog, boot validation, and bot_registry for per-bot MCP server toggles
- [x] Update thread_create and thread_registry to freeze all tools of each enabled MCP server at thread creation
- [x] Update HTTP API (web.gleam) for bot mcp_servers
- [x] Update Settings UI (settings.gleam) to show MCP server on/off switches per bot and remove per-tool MCP listings from bot tool picker
- [x] Update and add unit tests, run gleam test and squirrel check

## Summary of Changes

- **Schema & SQL**: Added [0008_bot_mcp_servers.sql](../sql/migrations/0008_bot_mcp_servers.sql) adding `bot.mcp_servers text[] not null default '{}'` and backfilling any existing per-tool MCP entries from `bot.tools` into `bot.mcp_servers`. Updated `insert_bot`, `update_bot`, `list_bots`, and `get_bot` queries and regenerated `src/nexus/store/sql.gleam`.
- **Bot domain & validation**: Added `mcp_servers: List(String)` to `bot.Bot`, `bot.BotParams`, and `bot.BotUpdate` with `normalize_mcp_servers`. Updated `bot_registry` and `boot` to validate `bot.tools` strictly against compiled + plugin tools and `bot.mcp_servers` against configured MCP servers. Simplified `tools.catalog` to enumerate compiled + plugin tools synchronously without live MCP `ListTools` calls.
- **Thread creation**: Forwarded `bot.mcp_servers` through `thread_create.create_thread_from_bot` and `thread_registry.create_dm`, updating `freeze_entries` to fetch and freeze all tools of each enabled MCP server in deterministic sorted order into `thread_toolset` (works orthogonally with default, custom, or chat-only `bot.tools`).
- **HTTP API**: Exposed `mcp_servers` on `GET /bots`, `POST /bots`, and `PATCH /bots/<id>` in `src/nexus/web.gleam`.
- **Settings UI**: Replaced per-tool MCP checkboxes in the bot tool picker with a dedicated `MCP servers` on/off switch fieldset in `src/nexus/ui/settings.gleam`, showing tool count / status badges, bot card `mcp: <name>` chips, and dialog header/footer summaries.
- **Verification**: Applied migration, passed `squirrel check`, `gleam check`, `gleam format --check`, and `gleam test` (1333 passed, 0 failures).
