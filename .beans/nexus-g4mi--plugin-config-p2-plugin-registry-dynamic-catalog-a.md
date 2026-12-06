---
# nexus-g4mi
title: 'Plugin config P2: plugin_registry, dynamic catalog, and env-var removal'
status: todo
type: task
priority: high
created_at: 2026-12-06T20:01:43Z
updated_at: 2026-12-06T20:18:57Z
parent: nexus-8h7r
blocked_by:
    - nexus-p8t3
---

Phase 2 of docs/plans/plugin-config.md:

- [ ] Implement src/nexus/tools/plugin_registry.gleam (boot load + decrypt-validate enabled rows with Errored(reason) fallback on decrypt/config/start failure, schema validation, AES-256-GCM encrypt/merge/clear with AAD 'plugin:<name>', dynamic plugin_sup start/restart/stop, masked reads, enabled ProviderTable projection)
- [ ] Rewire src/nexus/boot.gleam so plugin_sup and plugin_registry start after store
- [ ] Wire bot_registry and thread_registry to read enabled plugin tools dynamically from plugin_registry
- [ ] Filter disabled compiled-in plugin tools on thread hydration and refresh live thread tool bundles between turns on plugin toggle; update AGENTS.md frozen-toolset invariant
- [ ] Remove NEXUS_PLUGINS, NEXUS_SEARXNG_BASE_URL, and NEXUS_SEARXNG_TOKEN from config.gleam (failing boot loudly if still set), tests, docs/configuration.md, docs/nixos.md, ARCHITECTURE.md, AGENTS.md, nix/module.nix, and e2e specs (keep NEXUS_PLUGIN_TIMEOUT_MS and NEXUS_PLUGIN_MAX_OUTPUT_CHARS)
- [ ] Add offline tests (test/plugin_registry_test.gleam, updated plugin/config/registry tests)
