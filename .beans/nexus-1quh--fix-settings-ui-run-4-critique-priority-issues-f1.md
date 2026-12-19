---
# nexus-1quh
title: Fix Settings UI Run 4 critique priority issues (F1-F5)
status: completed
type: bug
priority: normal
created_at: 2026-12-19T22:31:32Z
updated_at: 2026-12-19T22:41:24Z
---

Implement the 5 Priority Issues (F1-F5) from the Settings UI Run 4 critique:

- [x] F1: Style the 5 unstyled <p class="field-error"> messages in Plugins & MCP (route editor errors through form_error/.form-error; use settings-error on plugin_row and mcp_row with margin: 0)
- [x] F2: Fix .provider-sub.muted WCAG AA contrast failure (full --pico-muted-color; promote custom overrides to --pico-color)
- [x] F3: Fix static-token (NEXUS_UI_TOKEN) Account tab copy
- [x] F4: Fix inverted row action hierarchy (.ctl.danger-quiet resting color to --pico-muted-color)
- [x] F5: Differentiate operational status badges (.badge.ok using --nexus-status-ok for enabled/active)
- [x] Add/update offline tests in test/ui_test.gleam and check e2e/browser.spec.mjs
- [x] Run gleam format, gleam test, and impeccable detect

## Summary of Changes

- **F1 (Plugins & MCP error styling):** Standardized `form_error` (plus `form_error_with_id`) in `src/nexus/ui/settings.gleam` on `class="form-error"` (with `overflow-wrap: anywhere` in `src/nexus/ui/page.gleam`), routed `plugin_edit_editor`, `mcp_add_editor`, and `mcp_edit_editor` general errors through it, and switched `plugin_row` and `mcp_row` errored-state `<p>` tags to `class="settings-error"` with `.provider-row p.settings-error { margin: 0; }`.
- **F2 (`.provider-sub.muted` WCAG AA contrast):** Removed the 60% `color-mix` dim on `.provider-sub.muted` in `src/nexus/ui/page.gleam` (keeping full `var(--pico-muted-color)`), added `.provider-sub.override { color: var(--pico-color); }`, and applied `.provider-sub.override` to custom prompt excerpts, explicit chat-only lines, and non-default workspace summaries in `bot_meta_lines` and `bot_workspace_summary`.
- **F3 (Static-token Account tab copy):** Updated `account_section` when `has_account == False` to show subtitle `"Current authentication session."` and a muted note inside `.account-summary` explaining static `NEXUS_UI_TOKEN` authentication.
- **F4 (Row action hierarchy):** Changed `#app .ctl.danger-quiet` resting color in `src/nexus/ui/page.gleam` from `var(--pico-color)` to `var(--pico-muted-color)` while preserving crimson `:hover` / `:focus-visible` and `@media (hover: none)` rules.
- **F5 (Operational status badges):** Added `.badge.ok, #app .settings-page .badge.ok` using `--nexus-status-ok` in `src/nexus/ui/page.gleam` and applied `span_badge("ok", ...)` to `enabled` on `plugin_row` / `mcp_row` and `active` on `user_row`.
- **Tests & verification:** Updated existing assertions in `test/ui_test.gleam` and `test/web_test.gleam`, added `settings_critique_r4_f1_to_f5_test` in `test/ui_test.gleam`, verified `e2e/browser.spec.mjs` selectors stay compatible, and ran `gleam format --check src test`, `gleam test` (1362 passed, 0 failures), and `impeccable detect` (0 anti-patterns).
