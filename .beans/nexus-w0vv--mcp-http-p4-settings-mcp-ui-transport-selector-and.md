---
# nexus-w0vv
title: 'MCP HTTP P4: Settings → MCP UI transport selector and masked HTTP headers'
status: todo
type: task
priority: normal
created_at: 2026-12-13T18:50:57Z
updated_at: 2026-12-13T18:50:57Z
parent: nexus-mvo7
blocked_by:
    - nexus-rbp3
---

Update the Settings → MCP tab (`src/nexus/ui/settings.gleam`) so admins can configure and manage HTTP MCP servers alongside stdio servers (see #258).

- [ ] Add a transport selector (`Stdio` / `HTTP`) to the Settings → MCP add/edit dialog in `src/nexus/ui/settings.gleam`
- [ ] Conditionally render stdio fields (command, args, masked env vars) vs HTTP fields (endpoint URL input + masked HTTP headers key/value editor with per-header clear, matching the existing env var UX)
- [ ] Display transport badge and endpoint URL (as inert Lustre text nodes — no `innerHTML`) on MCP server cards in `McpTab`
- [ ] Wire form submission and inline validation error rendering for `AddParams` / `UpdateParams` HTTP fields
- [ ] Add offline UI tests in `test/ui_test.gleam` covering HTTP server creation, edit with masked header keep/clear, transport badge/URL display, validation errors, and hostile-text safety
