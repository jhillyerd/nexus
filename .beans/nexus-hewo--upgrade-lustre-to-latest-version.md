---
# nexus-hewo
title: Upgrade lustre to latest version
status: completed
type: task
priority: normal
created_at: 2026-12-06T18:39:58Z
updated_at: 2026-12-06T18:43:07Z
---

Upgrade the lustre dependency to the latest release on Hex, update any breaking API or server component changes, and verify all tests pass.

- [x] Check latest lustre version and changelog/breaking changes (5.7.1 -> 5.8.0)
- [x] Update gleam.toml and manifest.toml
- [x] Fix any compilation, deprecation, or behavioral issues (none required; zero compiler warnings)
- [x] Run test suite and verify everything passes (1323 passed, no failures)

## Summary of Changes

Upgraded `lustre` from `v5.7.1` to `v5.8.0` (latest on Hex) in `gleam.toml` (`>= 5.8.0 and < 6.0.0`) and `manifest.toml`. Verified `priv/static/lustre-server-component.mjs` is present, `gleam check` compiles cleanly with zero warnings, and `gleam test` passes all 1323 tests.
