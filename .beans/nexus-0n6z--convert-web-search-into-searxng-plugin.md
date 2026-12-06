---
# nexus-0n6z
title: Convert web_search into searxng plugin
status: completed
type: task
priority: normal
created_at: 2026-12-06T05:11:30Z
updated_at: 2026-12-06T05:16:59Z
---

Convert compiled-in `web_search` tool into a tier-1 compiled-in plugin (`searxng`, tool `search`, wire name `searxng__search`).

## Decisions
- Plugin name: `searxng`, tool name: `search` (wire name `searxng__search`)
- Clean break: no SQL migration for legacy `web_search` rows
- Explicit `NEXUS_PLUGINS=searxng`; pass `Config` into `plugin.by_config_name(name, cfg)` (keeps `NEXUS_SEARXNG_BASE_URL` / `NEXUS_SEARXNG_TOKEN`)
- Fail boot loudly if `searxng` is enabled without `NEXUS_SEARXNG_BASE_URL`
- Opt-in per bot only (removed from compiled catalog and `default_names`)

## Tasks
- [x] Convert `web_search.gleam` into tier-1 plugin module (`plugin_searxng.gleam`) and wire into `plugin.gleam`
- [x] Remove `web_search` from compiled catalog (`tools.gleam`) and update any callers/docs/NixOS module
- [x] Update tests (`web_search_test`, `plugin_test`, `tools_test`, `m3_prefix_test`, etc.)
- [x] Run `gleam test` and `gleam format --check`


## Summary of Changes
- Replaced `src/nexus/tools/web_search.gleam` with tier-1 plugin `src/nexus/tools/plugin_searxng.gleam` (plugin `searxng`, tool `search`, qualified wire name `searxng__search`).
- Wired `searxng` into `plugin.by_config_name(name, cfg)` in `src/nexus/tools/plugin.gleam`, failing boot loudly if `NEXUS_SEARXNG_BASE_URL` is unset when `searxng` is listed in `NEXUS_PLUGINS`.
- Removed `web_search` from compiled catalog and `default_names` in `src/nexus/tools.gleam` (search is now opt-in per bot).
- Updated config comments, `docs/configuration.md`, and `nix/module.nix`.
- Replaced `test/web_search_test.gleam` with `test/plugin_searxng_test.gleam` (including boot mount, end-to-end execution, and missing-base-URL refusal tests) and updated `plugin_test`, `tools_test`, `codemode_test`, `thread_registry_test`, `m3_prefix_test`, and `utility_test`.
- Verified `gleam format --check` and `gleam test` (1322 passed, 0 failures).
