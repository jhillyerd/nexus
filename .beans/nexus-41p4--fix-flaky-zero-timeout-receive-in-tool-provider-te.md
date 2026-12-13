---
# nexus-41p4
title: Fix flaky zero-timeout receive in tool_provider_test
status: completed
type: bug
priority: normal
created_at: 2026-12-13T20:28:09Z
updated_at: 2026-12-13T20:31:18Z
---

CI failed in `tool_provider_test.run_cancel_re_signals_and_notifies_provider_test` at line 383 (`process.receive(calls, 0)` returned `Error(Nil)`).

The runner's `report` message is unordered with the fake provider actor's asynchronous `CallParts` send to `calls`, so a 0 ms receive flakes whenever the fake actor has not yet been scheduled before the test checks `calls`. `run_late_reply_is_inert_test` has the same latent 0 ms receive on `calls` at line 450.

- [x] Fix `run_cancel_re_signals_and_notifies_provider_test` to synchronize on `calls` with a bounded timeout before cancelling
- [x] Fix latent 0 ms `calls` receive in `run_late_reply_is_inert_test`
- [x] Verify with `gleam format --check src test` and `gleam test`

## Summary of Changes

- Confirmed the flake is purely a test synchronization race (not a concurrency bug in `tool_provider.run`): the runner process can consume `cancel`, re-signal, send `Cancelled(ref)`, and post `report` before the BEAM schedules the fake provider actor to process `Call(ref, ...)` and send `CallParts` to `calls`.
- Updated `run_cancel_re_signals_and_notifies_provider_test` in `test/tool_provider_test.gleam` to wait on `process.receive(calls, 2000)` before sending `cancel`, ensuring the call is genuinely in flight and eliminating the 0 ms receive race.
- Updated the sibling latent 0 ms `process.receive(calls, 0)` in `run_late_reply_is_inert_test` to `process.receive(calls, 2000)`.
- Verified `gleam format --check src test`, full `gleam test` (1366 passed), and 50 consecutive EUnit iterations of `tool_provider_test`.
