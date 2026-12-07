---
# nexus-g4mi
title: 'Plugin config P2: plugin_registry, dynamic catalog, and env-var removal'
status: completed
type: task
priority: high
created_at: 2026-12-06T20:01:43Z
updated_at: 2026-12-07T06:40:28Z
parent: nexus-8h7r
blocked_by:
    - nexus-p8t3
---

Phase 2 of docs/plans/plugin-config.md:

- [x] Implement src/nexus/tools/plugin_registry.gleam (boot load + decrypt-validate enabled rows with Errored(reason) fallback on decrypt/config/start failure, schema validation, AES-256-GCM encrypt/merge/clear with AAD 'plugin:<name>', dynamic plugin_sup start/restart/stop, masked reads, enabled ProviderTable projection)
- [x] Rewire src/nexus/boot.gleam so plugin_sup and plugin_registry start after store
- [x] Wire bot_registry and thread_registry to read enabled plugin tools dynamically from plugin_registry
- [x] Filter disabled compiled-in plugin tools on thread hydration and refresh live thread tool bundles between turns on plugin toggle; update AGENTS.md frozen-toolset invariant
- [x] Remove NEXUS_PLUGINS, NEXUS_SEARXNG_BASE_URL, and NEXUS_SEARXNG_TOKEN from config.gleam (failing boot loudly if still set), tests, docs/configuration.md, docs/nixos.md, ARCHITECTURE.md, AGENTS.md, nix/module.nix, and e2e specs (keep NEXUS_PLUGIN_TIMEOUT_MS and NEXUS_PLUGIN_MAX_OUTPUT_CHARS)
- [x] Add offline tests (test/plugin_registry_test.gleam, updated plugin/config/registry tests)

## Summary of Changes

- Implemented `src/nexus/tools/plugin_registry.gleam` with boot load, enabled-row decrypt/validate with `Errored(reason)` fallback, schema validation for all 5 `FieldKind`s, AES-256-GCM secret encrypt/merge/clear (AAD `"plugin:" <> name`), `supervision.Transient` `factory_supervisor` lifecycle, masked `PluginInfo` reads, and live `ProviderTable` projection.
- Added graceful `plugin.stop`, `plugin.definitions()`, `plugin.is_compiled_plugin_name`, `plugin.is_compiled_plugin_tool`, and public `plugin.catalog_entries` in `src/nexus/tools/plugin.gleam`; updated `mcp_adapter.gleam` to check collisions against compiled-in plugin names.
- Rewired `src/nexus/boot.gleam` to start `plugin_sup` + `plugin_registry` inside the root supervisor right after `store`, with `bot_registry` reading live plugin tools dynamically and `plugin_registry` notifying `thread_registry` on mutations.
- Added `thread.UpdateToolset` and `thread_registry.PluginsChanged` for between-turn live thread toolset refresh, plus disabled compiled-in plugin filtering during `lazy_start` hydration (while still failing loudly on unknown tool names).
- Removed `NEXUS_PLUGINS`, `NEXUS_SEARXNG_BASE_URL`, and `NEXUS_SEARXNG_TOKEN` from `config.gleam` (failing boot loudly if still set), tests, `docs/configuration.md`, `docs/nixos.md`, `ARCHITECTURE.md`, `AGENTS.md`, `nix/module.nix`, and e2e specs (`e2e/lib.mjs`, `e2e/browser.spec.mjs`, `e2e/integration.spec.mjs`).
- Added comprehensive offline tests in `test/plugin_registry_test.gleam` and updated plugin/config/mcp/tools/registry tests.
