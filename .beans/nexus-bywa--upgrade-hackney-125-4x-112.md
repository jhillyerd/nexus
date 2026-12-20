---
# nexus-bywa
title: Upgrade hackney 1.25 -> 4.x (#112)
status: completed
type: task
priority: normal
created_at: 2026-12-20T20:37:15Z
updated_at: 2026-12-20T20:50:51Z
---

Upgrade hackney from 1.25.0 to 4.15.0 (GitHub #112):
- [x] Bump hackney in gleam.toml and update manifest.toml (1.25.0 -> 4.15.0)
- [x] Update nexus_hackney_ffi.erl + nexus/llm/hackney.gleam for 4.x direct body responses and 1xx informational messages
- [x] Migrate nexus_net_ffi.erl bounded_request from sync stream_body to pull-paced {async, once} + total deadline (reverted #139 worker-kill workaround; hackney 4.x bounds TLS handshake via connect_timeout)
- [x] Tighten stream_next pacing and 1xx handling in openai.gleam, mcp_http.gleam, mcp_oauth.gleam
- [x] Add Connection: close on early-reject web.gleam responses (401/403/closed POST /setup) so Mist closes cleanly instead of corrupting keep-alive connections reused by hackney 4.x's pool
- [x] Update stalled TLS handshake test in test/http_fetch_test.gleam
- [x] Offline verification: gleam build --warnings-as-errors, gleam test (1364 passed), gleam format --check src test
- [x] Live/e2e evidence bar: e2e/browser.spec.mjs (32 passed, 0 failed), live Bifrost HTTPS list_models + SSE streaming + KV-cache prefix hit (dgx1/smart: 0 -> 4896 cached_tokens, TTFT 2805ms -> 1000ms; fractal/fast: 466ms -> 177ms), HTTPS net.fetch 256B truncation, and stream idle-timeout check (407ms for 400ms budget)

## Summary of Changes

- Upgraded `hackney` from `1.25.0` to `4.15.0` in `gleam.toml` / `manifest.toml`.
- Updated `src/nexus_hackney_ffi.erl` and `src/nexus/llm/hackney.gleam` for 4.x direct-body responses and 1xx `Informational` async messages.
- Rewrote `src/nexus_net_ffi.erl:bounded_request/6` onto pull-paced `{async, once}` + `hackney:stream_next/1` with a monotonic total deadline, reverting #139's throwaway-worker kill wrapper now that hackney 4.x bounds TLS handshakes with `connect_timeout`.
- Tightened `stream_next` pacing and 1xx handling in `openai.gleam`, `mcp_http.gleam`, and `mcp_oauth.gleam`.
- Added `Connection: close` to early-reject responses in `src/nexus/web.gleam` (`401`/`403`/closed `POST /setup`) so Mist closes cleanly rather than corrupting keep-alive connections reused by hackney 4.x's pool.
- Updated `stalled_tls_handshake_is_deadline_bounded_test` in `test/http_fetch_test.gleam` to assert the 1s `connect_timeout` directly.
- Verified with `gleam build --warnings-as-errors`, `gleam test` (1364 passed), `gleam format --check src test`, `e2e/browser.spec.mjs` (32 passed), and live Bifrost + HTTPS fetch + stream idle-timeout checks.
