---
# nexus-92fi
title: 'Plugin config P3: Settings UI PluginsTab with schema-driven forms'
status: todo
type: task
priority: high
created_at: 2026-12-06T20:01:47Z
updated_at: 2026-12-06T20:01:47Z
parent: nexus-8h7r
blocked_by:
    - nexus-g4mi
---

Phase 3 of docs/plans/plugin-config.md (no HTTP API — Lustre server component talks directly to plugin_registry):

- [ ] Thread plugin_registry subject into src/nexus/ui.gleam and src/nexus/ui/settings.gleam
- [ ] Add PluginsTab to SettingsTab listing all compiled-in plugins with status badge, description, and exposed tools
- [ ] Build schema-driven <dialog open> config editor supporting StringField, UrlField, SecretField (masked with keep-existing + explicit clear), IntField, BoolField, enable/disable toggle, and inline validation errors
- [ ] Refresh Bot dialog tool picker when plugin enabled state changes
- [ ] Add offline UI tests in test/ui_test.gleam (list load, schema form rendering, secret keep/clear, enable/disable, error handling, hostile text)
