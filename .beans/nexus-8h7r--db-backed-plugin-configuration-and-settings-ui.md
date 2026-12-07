---
# nexus-8h7r
title: DB-backed plugin configuration and Settings UI
status: completed
type: epic
priority: high
created_at: 2026-12-06T20:01:33Z
updated_at: 2026-12-07T19:28:00Z
---

Replace env-var plugin configuration (NEXUS_PLUGINS, NEXUS_SEARXNG_*) with Postgres persistence, AES-256-GCM encrypted secrets, dynamic plugin_registry supervision, and a schema-driven Plugins tab in Settings (no HTTP API). See docs/plans/plugin-config.md.

## Summary of Changes

All four phases of `docs/plans/plugin-config.md` (compiled-in plugin schemas/persistence, `plugin_registry` + dynamic supervision, Settings → Plugins UI, and DB-backed MCP server config + `mcp_registry` + Settings → MCP UI) are complete and verified.
