---
# nexus-pod9
title: Resolve thread workspace network policy live from bot config
status: completed
type: feature
priority: normal
created_at: 2026-12-13T00:46:10Z
updated_at: 2026-12-13T00:50:49Z
---

Threads currently freeze workspace_net and workspace_domains at creation time, forcing users to start a new thread whenever they toggle proxy mode or add hosts to a bot's domain allowlist. Resolve workspace_net and workspace_domains live from bot_registry on each turn, falling back to the thread's stored snapshot only if the bot was deleted or unavailable.

- [x] Update env_toolset in thread_registry to resolve workspace_net and workspace_domains live from bot_registry
- [x] Add unit tests covering live bot updates (tier + allowlist), hydrated threads, and deleted-bot fallback
- [x] Update docs (docs/api.md, docs/configuration.md) to reflect live network policy resolution
- [x] Run gleam test and verify all tests pass

## Summary of Changes

- Updated `env_toolset` in `src/nexus/thread/thread_registry.gleam` to resolve `workspace_net` and `workspace_domains` live from `bot_registry` on each turn via `workspace_net_ask`, falling back to the thread's creation-time snapshot if the bot was deleted (`bot_id == None` or `Unknown`) or the bot registry is unreachable.
- Updated doc comments in `src/nexus/thread/thread_registry.gleam` and `src/nexus/workspace.gleam`, plus user-facing docs in `docs/api.md` and `docs/configuration.md`.
- Added `env_workspace_net_follows_live_bot_updates_test` and `env_hydrated_thread_follows_live_bot_network_policy_test` in `test/thread_registry_test.gleam`.
- Verified `gleam format --check src test` and `gleam test` (1358 passed, 0 failures).
