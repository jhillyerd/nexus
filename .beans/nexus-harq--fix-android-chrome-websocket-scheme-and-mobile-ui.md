---
# nexus-harq
title: Fix Android Chrome WebSocket scheme and mobile UI polish
status: completed
type: bug
priority: normal
created_at: 2026-12-04T02:47:19Z
updated_at: 2026-12-04T03:30:02Z
---

Fix issues found while inspecting Nexus in Android Chrome (pixel5_api34, Chrome 113):

- [x] Normalize Lustre server-component route to explicit ws:/wss: scheme before upgrade so Chrome <= 113 / older WebViews connect instead of throwing DOMException
- [x] Align and clean up the Threads drawer header (THREADS / New / close button)
- [x] Fix Thread info modal Context & Cache telemetry layout so tokens and estimated do not crowd onto one cramped line
- [x] Add spacing between the New thread Bot picker bar and the composer divider
- [x] Improve composer placeholder on touch/mobile devices without breaking desktop keyboard hints or existing tests
- [x] Verify all fixes with gleam test and live Android Chrome screenshots

## Summary of Changes

- Normalized `<lustre-server-component route>` in `thread_js()` (`src/nexus/ui/page.gleam`) to explicit `ws:`/`wss:` URLs at boot and on `lustre:close` reconnect so Chrome <= 113 and older WebViews connect instead of throwing `DOMException`.
- Styled `#new-thread` to match compact chrome buttons (`--nexus-text-sm`, `.28rem .7rem`) and made mobile `#drawer-close` a clean borderless close glyph matching modal close buttons.
- Changed estimated token provenance in Thread Info (`src/nexus/ui.gleam`, `context_usage_detail`) from ` · estimated` to ` (estimated)` (matching the tooltip and wrapping naturally when needed).
- Changed `#composer-bot` padding to symmetric `.55rem .75rem` so the Bot picker does not touch the composer divider.
- Emitted `data-mobile-placeholder` alongside `placeholder` in `src/nexus/ui.gleam` and added attribute-driven `composer_placeholder_js()` in `src/nexus/ui/page.gleam` to swap on `(max-width: 900px), (pointer: coarse)` with zero text matching.
- Updated `test/ui_test.gleam` and added `m3_android_chrome_ws_scheme_and_mobile_polish_test` in `test/web_test.gleam`; verified `gleam test` (1277 passed) and live screenshots on `pixel5_api34` (Android 14 / Chrome 113).
