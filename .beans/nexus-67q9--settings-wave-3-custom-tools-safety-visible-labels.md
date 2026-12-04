---
# nexus-67q9
title: 'Settings Wave 3: Custom tools safety, visible labels, and copy clarity'
status: todo
type: task
priority: normal
tags:
    - ui
    - settings
    - wave-3
created_at: 2026-12-04T06:47:05Z
updated_at: 2026-12-04T06:47:05Z
parent: nexus-2znt
blocked_by:
    - nexus-3cw0
---

Eliminate hidden-meaning traps, disappearing placeholders, and opaque jargon in Settings (`F3`, `F9`, `F12`, `F16`, `F17`, `F20`, `F24`).

## Checklist
- [ ] Show live tool selection count + "0 selected — saves as chat-only (no tools)" warning, badge `(default)` tools, and pre-check deployment defaults when switching Custom tools OFF → ON + "Defaults" button (`F3`)
- [ ] Add explicit visible `<label for>` elements above every Provider and Bot input/textarea (`F9`)
- [ ] Mark disabled providers as "(disabled)" in Bot selects with inline warning; surface known pinning-bot count on Provider delete confirmation (`F12`)
- [ ] Collapse `>5` Provider `Test` models inside `<details>`, handle 0 models cleanly, branch Edit Provider key hint on `p.has_key`, and show "Testing…" on active button (`F16`)
- [ ] Rename "Block inbound"/"inbound off" to "Block bot DMs"/"bot DMs off", standardize "Model", add 1-click "Use X" context-window button, note `WorkspaceBot` GC on delete, and switch bot card separator to `·` (`F17`, `F20`, `F24`)
- [ ] Add/update offline UI regression tests (`gleam test`)
