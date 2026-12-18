---
# nexus-veiv
title: Remove high-confidence redundant tests
status: completed
type: task
priority: normal
created_at: 2026-12-18T03:08:55Z
updated_at: 2026-12-18T03:15:27Z
---

Prune the high-confidence duplicate, strictly subsumed, dead/trivial, and store_mock-only/store_contract-subsumed tests identified in the codebase test redundancy audit.

- [x] Remove direct duplicate and strictly subsumed tests across test suite
- [x] Remove trivial, dead, and broken-assertion tests
- [x] Remove mock-only and store_contract-subsumed store tests
- [x] Clean up any newly unused test helpers/imports
- [x] Run gleam format --check src test and gleam test with zero new warnings

## Summary of Changes

- Removed 50 high-confidence redundant tests across 22 test files (22 direct duplicates / strictly subsumed, 7 trivial / dead / broken-assertion, 21 mock-only / `store_contract_test`-subsumed).
- Deleted `test/store_mcp_test.gleam` (headers/OAuth round-trips subsumed by `store_contract_test` and `mcp_registry_test`; folded the two uniquely-pinned SQL semantics — name-ordered `list_mcp_servers` and `created_at` preservation on conflict re-upsert — into `case_mcp_servers_and_oauth` in `src/nexus/store/contract.gleam`).
- Planted `DATABASE_URL` and `NEXUS_ENCRYPTION_KEY` by name in `stdio_child_environment_is_allowlisted_test` (`test/mcp_test.gleam`) and updated the stale module doc in `test/mcp_registry_test.gleam`.
- Preserved the closed-chip non-leakage assertions from `view_chip_shows_name_only_test` inside `view_popup_shows_full_call_test` in `test/ui_test.gleam`.
- Removed newly unused imports (`envoy`, `store_mock`, `gleam/bit_array`, `gleam/list`, `nexus/bot`, `nexus/thread`, `nexus/llm/provider`) and private helpers (`with_env_var`, `collect_env_stdout`, `summary`, `fresh_meta`, `stored_summary`, `create_provider`).
- Verified with `gleam check` (0 warnings), `gleam format --check src test` (clean), and `gleam test` (1426 -> 1376 passed, 0 failures).
