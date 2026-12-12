---
# nexus-mx0s
title: Show read-only thread and failure notice when lazy_start fails
status: completed
type: bug
priority: normal
created_at: 2026-12-12T05:52:23Z
updated_at: 2026-12-12T06:28:49Z
---

When a dormant thread fails lazy_start (e.g. unknown tool name like web_search, disabled/unavailable provider), the UI currently drops the error silently and shows a blank chat pane.

## Checklist
- [x] Extract transcript replay helper in thread.gleam
- [x] Add Join (with read-only replay fallback) and Leave (live-only) to thread_registry.gleam
- [x] Surface read-only banner, disabled composer/actions, and failure reason in ui.gleam + page.gleam
- [x] Add unit tests in thread_registry_test.gleam and ui_test.gleam
- [x] Run gleam test and verify all tests pass

## Summary of Changes

- Extracted `thread.replay_transcript` from `thread.handle` (`Join`) so persisted transcripts can be replayed without starting a live thread actor.
- Added `thread_registry.join_thread` (`Join` / `JoinResult`) and `thread_registry.leave_thread` (`Leave`). When `lazy_start` or `retry_rehydrate` fails (e.g. unknown tool name like `web_search`, disabled/unconfigured provider, or actor start failure), `join_thread` replays the persisted transcript read-only onto the subscriber and returns `ReadOnly(reason)`. `leave_thread` only detaches from already-live actors, avoiding spurious `lazy_start` retries when switching away from a broken thread.
- Updated `ui.gleam` and `page.gleam` to display `#read-only-bar` (`role="alert"`) with the failure reason above the composer, disable the composer, Send, retry, and compaction controls while read-only, and clear read-only state on thread switch (ignoring stale `JoinReadOnly` replies by visit generation).
- Added unit tests in `test/thread_registry_test.gleam` and `test/ui_test.gleam`; all 1338 tests pass.

## Review Follow-ups (OCR)
- Offloaded read-only replay onto an unlinked one-shot process (`replay_read_only`) so slow store reads/replays never block the registry actor, and reused the already-rebuilt transcript when actor startup fails.
- Sanitized store-failure reasons surfaced in `#read-only-bar` (`"thread history could not be loaded"`), keeping raw store errors in `log_store_error`.
- Extracted `is_read_only(model)` in `ui.gleam` and made `#read-only-bar` channel-aware.
