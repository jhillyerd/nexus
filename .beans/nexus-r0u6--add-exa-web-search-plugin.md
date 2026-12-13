---
# nexus-r0u6
title: Add exa web-search plugin
status: completed
type: feature
created_at: 2026-12-13T03:43:52Z
updated_at: 2026-12-13T03:43:52Z
---

Add a compiled-in plugin_searxng-style plugin for the Exa (exa.ai) search API: POST https://api.exa.ai/search with x-api-key auth, returning title/url/snippet results.

## Summary of Changes

Added `src/nexus/tools/plugin_exa.gleam` (compiled-in `exa` plugin,
`exa__search` tool) modeled on plugin_searxng: POST `<base_url>/search` with
`x-api-key` auth, `type: auto`, `numResults: 5`, `contents.highlights`;
renders title/url/snippet JSON. `base_url` defaults to https://api.exa.ai
(UrlField, optional); the API key is a required SecretField never echoed in
results or errors. Registered in `plugin.definitions()`; test
`plugin_registry_test` boot list updated; new `plugin_exa_test.gleam`
covers roundtrip, missing-key refusal, boot mount, and slash/encoding cases.
