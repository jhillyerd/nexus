---
# nexus-92fi
title: 'Plugin config P3: Settings UI PluginsTab with schema-driven forms'
status: completed
type: task
priority: high
created_at: 2026-12-06T20:01:47Z
updated_at: 2026-12-07T06:51:52Z
parent: nexus-8h7r
blocked_by:
    - nexus-g4mi
---

Phase 3 of docs/plans/plugin-config.md (no HTTP API — Lustre server component talks directly to plugin_registry):

- [x] Thread plugin_registry subject into src/nexus/ui.gleam and src/nexus/ui/settings.gleam
- [x] Add PluginsTab to SettingsTab listing all compiled-in plugins with status badge, description, and exposed tools
- [x] Build schema-driven <dialog open> config editor supporting StringField, UrlField, SecretField (masked with keep-existing + explicit clear), IntField, BoolField, enable/disable toggle, and inline validation errors
- [x] Refresh Bot dialog tool picker when plugin enabled state changes
- [x] Add offline UI tests in test/ui_test.gleam (list load, schema form rendering, secret keep/clear, enable/disable, error handling, hostile text)

## Summary of Changes

- Threaded `plugin_registry` subject from `boot.gleam` → `web.gleam` → `ui/runtime.gleam` → `ui.Flags` → `ui.gleam` → `ui/settings.gleam` (no HTTP API).
- Added `PluginsTab` to `SettingsTab` listing all compiled-in plugins with status badges (`enabled` / `disabled` / `error`), descriptions, exposed qualified tool names, and quick Enable/Disable + Configure controls.
- Built schema-driven `<dialog open>` config editor rendering `StringField`, `UrlField`, `SecretField` (masked password input with keep-existing placeholder + explicit `Clear saved secret` checkbox), `IntField`, and `BoolField`, plus enable/disable checkbox and inline validation errors.
- Reset cached `bot_tools` catalog on successful plugin toggle/save so the Bot dialog tool picker immediately reflects newly enabled/disabled plugin tools.
- Added offline UI tests in `test/ui_test.gleam` covering list load, schema form rendering, secret keep/clear, enable/disable, error handling, Bot tool picker refresh, and hostile text escaping (`gleam test`: 1332 passed, 0 failed).
