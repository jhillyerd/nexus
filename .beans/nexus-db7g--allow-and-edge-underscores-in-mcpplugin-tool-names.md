---
# nexus-db7g
title: Allow '__' and edge underscores in MCP/plugin tool names
status: completed
type: bug
priority: normal
created_at: 2026-12-20T19:20:47Z
updated_at: 2026-12-20T19:23:59Z
---

MCP servers like Home Assistant expose tool names containing '__' (e.g. assist_satellite__broadcast). Because provider/server names still forbid '__' and leading/trailing '_', splitting on the first '__' is injective and unambiguous for any ^[a-zA-Z0-9_-]+$ tool name.

- [x] Add tool_provider.valid_tool_name allowing ^[a-zA-Z0-9_-]+$ and update tool_provider.split
- [x] Switch MCP, plugin, and thread_registry tool-name checks to valid_tool_name
- [x] Update and add unit tests for tool names with '__' and edge underscores
- [x] Run gleam format --check and gleam test

## Summary of Changes

- Added `tool_provider.valid_tool_name/1` allowing any non-empty `^[a-zA-Z0-9_-]+$` tool name (including `__` and leading/trailing `_`), while keeping `tool_provider.valid_name/1` strict on the provider/server half so `tool_provider.split/1` remains unambiguous and injective on the first `__`.
- Switched MCP catalog decoding (`src/nexus/tools/mcp.gleam`), plugin catalog validation (`src/nexus/tools/plugin.gleam`), and thread-creation MCP freeze validation (`src/nexus/thread/thread_registry.gleam`) to `tool_provider.valid_tool_name`.
- Updated and added unit tests in `test/tool_provider_test.gleam` and `test/mcp_test.gleam` (including Home Assistant's `assist_satellite__broadcast`).
- Verified `gleam format --check src test` and `gleam test` (1364 passed, 0 failures).
