---
# nexus-p8t3
title: 'Plugin config P1: typed plugin config schemas and plugin persistence'
status: completed
type: task
priority: high
created_at: 2026-12-06T20:01:38Z
updated_at: 2026-12-07T06:24:37Z
parent: nexus-8h7r
---

Phase 1 of docs/plans/plugin-config.md:

- [x] Add FieldKind, ConfigField, ResolvedConfig, BuildContext (carrying http_fetch_timeout_ms), and PluginDefinition types to tool_provider.gleam (leaf module to avoid import cycle with plugin.gleam)
- [x] Update plugin_example and plugin_searxng to declare typed config schemas and builders (searxng: required base_url UrlField, optional token SecretField)
- [x] Add migration sql/migrations/0006_plugin_config.sql with singular plugin table (name, enabled, settings_json, secrets_encrypted, key_version, timestamptz)
- [x] Add store SQL queries (list_plugins.sql, upsert_plugin.sql), regenerate sql.gleam via squirrel
- [x] Extend src/nexus/store.gleam and test/store_mock.gleam with plugin persistence methods and offline tests

## Summary of Changes

- Added `FieldKind`, `ConfigField`, `ResolvedConfig`, `BuildContext`, and `PluginDefinition` to `src/nexus/tools/tool_provider.gleam`.
- Added `definition()` schemas and builders to `src/nexus/tools/plugin_example.gleam` and `src/nexus/tools/plugin_searxng.gleam` (validating required `base_url` via `net.validate_url(_, True)` and optional `token` secret).
- Added `sql/migrations/0006_plugin_config.sql` (`plugin` table) and SQL queries `list_plugins.sql` / `upsert_plugin.sql`, regenerated `src/nexus/store/sql.gleam` via `squirrel`, and verified `squirrel check`.
- Extended `src/nexus/store.gleam`, `src/nexus/store/persist.gleam`, and `test/store_mock.gleam` with `StoredPlugin`, `list_plugins`, and `upsert_plugin`.
- Added offline tests in `test/store_plugin_test.gleam` (`gleam test`: 1326 passed, 0 failed).
