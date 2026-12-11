---
# nexus-o70q
title: Fix MCP server toggles not scrolling with bot config dialog content
status: completed
type: bug
priority: normal
created_at: 2026-12-11T04:01:26Z
updated_at: 2026-12-11T04:12:34Z
---

In #248, per-MCP-server toggles were added to the bot config dialog, but they don't scroll with the rest of the dialog content, making the cramped dialog unusable.

- [x] Diagnose why MCP server toggles don't scroll inside the bot config dialog
- [x] Fix the layout/CSS/markup so MCP server toggles scroll cleanly with the rest of the bot config content
- [x] Add/update tests and verify with gleam test

## Summary of Changes

- Removed nested `max-height: 15rem; overflow-y: auto;` from `.tool-picker-list` in `src/nexus/ui/page.gleam` so both the Tools picker and MCP servers picker flow at natural height inside the dialog's single scrollable `.settings-pop-body`.
- Added `flex-shrink: 0;` to `#app .dlg-tabpanel` in `src/nexus/ui/page.gleam` so tabpanels do not shrink to fit `.settings-pop-body` instead of letting `.settings-pop-body` scroll.
- Added `bot_tools_and_mcp_picker_scroll_with_dialog_body_test` in `test/web_test.gleam` and verified with `gleam test` (1335 passed).

- Changed per-bot MCP server items in `bot_mcp_picker` (`src/nexus/ui/settings.gleam`) from `role="switch"` to plain checkboxes to match built-in and plugin tool options, and pinned the behavior in `test/ui_test.gleam`.
