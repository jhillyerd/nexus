---
# nexus-67q9
title: 'Settings Wave 3: Custom tools safety, visible labels, and copy clarity'
status: completed
type: task
priority: normal
tags:
    - ui
    - settings
    - wave-3
created_at: 2026-12-04T06:47:05Z
updated_at: 2026-12-05T03:41:55Z
parent: nexus-2znt
blocked_by:
    - nexus-3cw0
---

Eliminate hidden-meaning traps, disappearing placeholders, and opaque jargon in Settings (`F3`, `F9`, `F12`, `F16`, `F17`, `F20`, `F24`).

## Checklist
- [x] Show live tool selection count + "0 selected — saves as chat-only (no tools)" warning, badge `(default)` tools, and pre-check deployment defaults when switching Custom tools OFF → ON + "Defaults" button (`F3`)
- [x] Add explicit visible `<label for>` elements above every Provider and Bot input/textarea (`F9`)
- [x] Mark disabled providers as "(disabled)" in Bot selects with inline warning; surface known pinning-bot count on Provider delete confirmation (`F12`)
- [x] Collapse `>5` Provider `Test` models inside `<details>`, handle 0 models cleanly, branch Edit Provider key hint on `p.has_key`, and show "Testing…" on active button (`F16`)
- [x] Rename "Block inbound"/"inbound off" to "Block bot DMs"/"bot DMs off", standardize "Model", add 1-click "Use X" context-window button, note `WorkspaceBot` GC on delete, and switch bot card separator to `·` (`F17`, `F20`, `F24`)
- [x] Add/update offline UI regression tests (`gleam test`)

## Summary of Changes

- **Custom tools safety (`F3`)**: Added `tools.bot_default_names/1` (shared between `thread_registry` and `boot`) and `is_default: Bool` on `bot_registry.CatalogTool`. In `src/nexus/ui/settings.gleam`, the tool picker now badges `(default)` tools, shows live selection counts (`N of M selected` / `N selected (K not in catalog)`), displays an explicit `0 selected — saves as chat-only (no tools)` warning callout when empty, adds a `Defaults` button (`BotToolsDefaults`), and pre-checks deployment defaults when flipping Custom tools OFF → ON with no picks (including deferred seeding if the catalog is still loading) without clobbering saved chat-only bots.
- **Visible `<label for>` elements (`F9`)**: Added visible `<label for>` elements and `.form-field` wrappers for Provider and Bot text fields, selects, and textareas (including the degraded tools free-text input) with unique matching IDs; tool-picker checkboxes retain wrapped labels while keyed input rotation remains intact.
- **Disabled providers & delete pinning count (`F12`)**: Suffixed disabled providers with `(disabled)` in Add/Edit Bot provider selects with an inline warning when selected; passed `bot_list` into `providers_section`/`provider_row` to report the known pinning-bot count on Provider delete confirmation.
- **Provider Test & Edit key hint (`F16`)**: Active Provider `Test` button now renders `Testing…` with `aria-busy="true"`; `models_status` handles 0 advertised models cleanly (`ok · connected (0 models advertised)`) and collapses `>5` models inside `<details class="models-details">`; Edit Provider API key placeholder and helper copy branch on `p.has_key`.
- **Copy clarity, 1-click context window, WorkspaceBot GC note, and `·` separator (`F17`, `F20`, `F24`)**: Renamed `Block inbound`/`Allow inbound`/`inbound off` to `Block bot DMs`/`Allow bot DMs`/`bot DMs off`, standardized `Model` labels/hints, added 1-click `Use X` button (`BotContextWindowApplied`) next to provider-reported context lengths within valid bounds, noted shared-workspace GC on `WorkspaceBot` delete confirmation, and switched the bot card separator from `/` to `·`.
- **Styling & regression tests**: Added Wave 3 CSS rules in `src/nexus/ui/page.gleam` and offline regression tests in `test/tools_test.gleam`, `test/ui_test.gleam`, and `test/web_test.gleam` (`1289 passed, no failures`).

- **OCR review fix**: Kept `bot_edit_sync_pending` armed across `BotContextWindowApplied` so clicking "Use X" before post-open `BotsLoaded` lands still reconciles tools and provider scope (with regression test).
