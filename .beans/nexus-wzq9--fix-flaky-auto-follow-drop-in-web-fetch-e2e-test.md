---
# nexus-wzq9
title: Fix flaky auto-follow drop in web_fetch e2e test
status: completed
type: bug
priority: normal
created_at: 2026-12-06T20:25:43Z
updated_at: 2026-12-06T21:10:12Z
---

Investigate and fix flaky e2e browser test failure in `tools: web_fetch chip opens a popup with args, result, and status`: `auto-follow died mid-turn: {"fromBottom":573,"jumpShown":true}`.

- [x] Diagnose root cause of auto-follow drop (UI autoscroll logic vs e2e test)
- [x] Implement fix and regression test coverage
- [x] Verify with `gleam test` and e2e browser suite

## Summary of Changes

### Root Cause
In `src/nexus/ui/page.gleam` (`autoscroll_js`), `dragged()` checked only `log.scrollTop < lastSetTop - 4 && log.scrollHeight >= lastSetHeight - 4`. When `#log`'s `clientHeight` grew (e.g., Test 4 restoring viewport height `500 -> 720` while `case:reasoning_long` was still streaming every 80ms, or composer/banner height changes), `maxScrollTop = scrollHeight - clientHeight` dropped with `scrollHeight` unchanged and the browser clamped `scrollTop` downward. If a streamed chunk's `MutationObserver` or `toBottom()`'s `requestAnimationFrame` callback ran before `window`'s `resize` event reset `lastSetTop`, `dragged()` misread the clamp as a user scrollbar drag and called `unpin()`. Once unpinned, subsequent turns (including `web_fetch`) stopped following and failed with `fromBottom: 573, jumpShown: true`.

### Fix
- `src/nexus/ui/page.gleam` (`autoscroll_js`):
  - Track `lastSetClientHeight` alongside `lastSetTop` / `lastSetHeight` and allow `clientHeight` growth (`grow = Math.max(0, log.clientHeight - lastSetClientHeight)`) in `dragged()`, so clamps from `clientHeight` growth are never misread as scrollbar drags while real upward drags still unpin.
  - Refresh `lastSetTop` / `lastSetHeight` / `lastSetClientHeight` in `onScroll` when still pinned at the bottom (`fromBottom <= 4`), and guard the echo check with `pinned`.
  - Observe `#log` with `ResizeObserver` (when available) so non-window box resizes also reset the baseline and re-settle when pinned.
  - Re-settle `#log` on live reasoning `<details>` `toggle` while pinned so fast collapse/reopen sequences cannot leave `lastSetTop` stale.
- `test/web_test.gleam`: Pin the new `lastSetClientHeight`, `ResizeObserver`, and bottom-clamp baseline refresh contracts in `m3_page_autoscroll_script_test`.
- `e2e/browser.spec.mjs`: Assert `#log` remains pinned immediately after Test 4's viewport restore + live reasoning settle so any regression fails directly at the source.

### Verification
- Reproduced the exact `dragged() -> unpin()` false positive in Playwright Chromium before the fix and verified it no longer triggers (including same-tick `MutationObserver` before `ResizeObserver`/`resize`), while real upward scrollbar drags still unpin.
- `gleam format --check`: passed
- `node --check` on emitted inline JS: passed
- `gleam test`: 1323 passed, 0 failures
- `node e2e/browser.spec.mjs`: 31 passed, 0 failed

### Review Follow-ups (Cubic PR #240)
- Require `lastSetTop >= 0` in `onScroll`'s echo guard so an invalidated baseline after a resize cannot mask an upward scroll as an echo.
- Pin `}).observe(log);` alongside `new ResizeObserver(` in `test/web_test.gleam`.
