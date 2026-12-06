---
# nexus-p8t3
title: 'Plugin config P1: typed plugin config schemas and plugin persistence'
status: todo
type: task
priority: high
created_at: 2026-12-06T20:01:38Z
updated_at: 2026-12-06T20:18:57Z
parent: nexus-8h7r
---

Phase 1 of docs/plans/plugin-config.md:

- [ ] Add FieldKind, ConfigField, ResolvedConfig, BuildContext (carrying http_fetch_timeout_ms), and PluginDefinition types to tool_provider.gleam (leaf module to avoid import cycle with plugin.gleam)
- [ ] Update plugin_example and plugin_searxng to declare typed config schemas and builders (searxng: required base_url UrlField, optional token SecretField)
- [ ] Add migration sql/migrations/0006_plugin_config.sql with singular plugin table (name, enabled, settings_json, secrets_encrypted, key_version, timestamptz)
- [ ] Add store SQL queries (list_plugins.sql, upsert_plugin.sql), regenerate sql.gleam via squirrel
- [ ] Extend src/nexus/store.gleam and test/store_mock.gleam with plugin persistence methods and offline tests
