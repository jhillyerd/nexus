---
# nexus-w0vv
title: 'MCP HTTP P4: Settings → MCP UI transport selector and masked HTTP headers'
status: completed
type: task
priority: normal
created_at: 2026-12-13T18:50:57Z
updated_at: 2026-12-14T00:52:25Z
parent: nexus-mvo7
blocked_by:
    - nexus-rbp3
---

Update the Settings → MCP tab (`src/nexus/ui/settings.gleam`) so admins can configure and manage HTTP MCP servers alongside stdio servers (see #258).

- [x] Add a transport selector (`Stdio` / `HTTP`) to the Settings → MCP add/edit dialog in `src/nexus/ui/settings.gleam`
- [x] Conditionally render stdio fields (command, args, masked env vars) vs HTTP fields (endpoint URL input + masked HTTP headers key/value editor with per-header clear, matching the existing env var UX)
- [x] Display transport badge and endpoint URL (as inert Lustre text nodes — no `innerHTML`) on MCP server cards in `McpTab`
- [x] Wire form submission and inline validation error rendering for `AddParams` / `UpdateParams` HTTP fields
- [x] Add offline UI tests in `test/ui_test.gleam` covering HTTP server creation, edit with masked header keep/clear, transport badge/URL display, validation errors, and hostile-text safety

## Summary of Changes

- Added `mcp_add_transport` / `mcp_edit_transport` state, `McpAddTransportChanged` / `McpEditTransportChanged` messages, and `Stdio` / `HTTP` transport `<select>` controls to the Settings → MCP Add and Edit dialogs in `src/nexus/ui/settings.gleam`.
- Conditionally rendered stdio fields (command, args, saved env key clear checkboxes, env textarea) vs HTTP fields (endpoint URL input, saved HTTP header clear checkboxes, `Name: Value` headers textarea) inside keyed form slots, with a muted secret-clear hint when switching transport on Edit.
- Added `stdio` / `http` transport badges to MCP server cards in `McpTab`, enabled Edit on HTTP rows (removing the Phase 3 interim guard), and updated the section intro copy.
- Wired `parse_mcp_add_form`, `parse_mcp_edit_form`, and `parse_header_lines` (case-insensitive duplicate detection, `Name: Value` validation, `clear_header:` extraction, and `expected_transport: Some(stored_transport)` optimistic concurrency) with inline `#add-mcp-error` / `#edit-mcp-<name>-error` alert rendering.
- Updated `settings_mcp_tab_renders_crud_dialogs_and_hostile_text_test` and added `settings_mcp_http_form_parsing_and_validation_test` in `test/ui_test.gleam` (`gleam test`: 1379 passed, `gleam format --check src test` & `gleam check` clean).
