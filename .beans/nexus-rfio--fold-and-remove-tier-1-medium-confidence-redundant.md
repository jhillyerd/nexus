---
# nexus-rfio
title: Fold and remove Tier 1 medium-confidence redundant tests
status: completed
type: task
priority: normal
created_at: 2026-12-18T06:45:08Z
updated_at: 2026-12-18T06:51:57Z
---

Fold unique assertions from 23 medium-confidence overlapping/mock-only tests into their surviving counterparts and the differential store contract suite, then remove the redundant tests and any newly unused helpers/imports.

- [x] Fold & remove 3 UI overlapping tests in test/ui_test.gleam
- [x] Fold 7 store_mock-only tests into src/nexus/store/contract.gleam and remove from store_*_test.gleam
- [x] Fold & remove 5 core/loop/utility/persistence tests (and dead store_mock.rewind if unused)
- [x] Fold & remove 8 web/mcp/plugin/tools/node/env/timing tests
- [x] Run gleam format --check src test, gleam check (0 warnings), and gleam test

## Summary of Changes

Folded unique assertions from all 23 Tier 1 redundant/mock-only tests into their surviving counterparts and the shared differential store contract (`src/nexus/store/contract.gleam`), then removed the 23 redundant tests:

- **UI (`test/ui_test.gleam`)**: Folded and removed 3 overlapping tests (`settings_wave6_disabled_referenced_provider_test`, `wave6_settings_offline_banner_test`, `send_requested_without_thread_is_noop_test`).
- **Store contract (`src/nexus/store/contract.gleam`, `test/store_provider_test.gleam`, `test/store_bot_test.gleam`, `test/store_node_test.gleam`)**: Folded 7 unique assertions into `contract.gleam` (preserving Postgres SQL semantics), removed the 7 subsumed mock-only tests, cleaned up unused imports/helpers (`bit_array`, `list`, `Some`, `crypto`, `test_key`, `key`), and updated stale module docs.
- **Core/loop/utility/persistence (`test/loop_test.gleam`, `test/utility_test.gleam`, `test/thread_persistence_test.gleam`, `test/store_mock.gleam`)**: Folded and removed 5 redundant tests (`stop_consumed_mid_script_by_codemode_skips_rest_test`, `utility_branch_with_corpus_is_messages_suffix_only_test`, `prepare_appends_exactly_one_user_message_test`, `duplicate_commit_is_idempotent_test`, `replay_after_missed_commit_repair_rows_test`) and removed unused `store_mock.rewind` / `Rewind`.
- **Web/MCP/Plugin/Tools/Node/Env/Timing**: Folded and removed 8 redundant tests plus duplicate/tautological assertions across `test/web_test.gleam`, `test/mcp_test.gleam`, `test/plugin_test.gleam`, `test/tools_test.gleam`, `test/node_test.gleam`, `test/node_protocol_test.gleam`, `test/env_test.gleam`, and `test/timing_test.gleam`.

### Verification
- `gleam format --check src test`: passed
- `gleam check` & `gleam build --warnings-as-errors`: 0 warnings
- `gleam test`: 1353 passed, 0 failures (down from 1376, -23 tests)
