---
# nexus-ijl6
title: 'Harden E2E browser suite (Pass 1): stream gates, restore race, observable scroll pin, direct BEAM boot'
status: completed
type: task
priority: high
created_at: 2026-12-18T21:02:41Z
updated_at: 2026-12-18T21:15:59Z
---

Pass 1 of E2E flake hardening based on recent GitHub Actions failures:

- [x] Fix organize restore-click race in e2e/browser.spec.mjs (wait for post-transition state outside .archive-group)
- [x] Add deterministic promise gates in e2e/services.mjs and migrate reasoning, reasoning_long, fetchslow, and utility (plus slow/loop if needed) off open-loop wall-clock sleeps
- [x] Expose data-pinned attribute in src/nexus/ui/page.gleam autoscroll_js() for #log and .reasoning-body and use it in scroll e2e assertions
- [x] Boot compiled BEAM directly in startNexus() instead of 3 concurrent gleam run processes, and dump server logs on waitHealthy timeout
- [x] Verify with gleam build --warnings-as-errors, gleam test, gleam format --check src test, and e2e/browser.spec.mjs

## Summary of Changes

- **Restore-click race (`e2e/browser.spec.mjs`)**: Wait for the restored row to leave `.archive-group` and appear under `.thread-group:not(.archive-group)` before clicking `.thread-main`.
- **Deterministic stream gates (`e2e/services.mjs`, `e2e/browser.spec.mjs`)**: Added `armGate`, `releaseGate`, `releaseAllGates`, `gateReached`, and `waitGate` (also unblocking on response close). Migrated `utility` (`utility:first`), `reasoning` (`reasoning:live`), `reasoning_long` (`:paused`, `:resume`, `:reopen`, `:finish`), `slow` (`slow:stop`), `fetch` (`fetch:round2` for loop chip test), and `fetchslow` (`fetchslow:round2`) off open-loop wall-clock sleeps with `try/finally` gate release.
- **Observable scroll pin state & popstate race fix (`src/nexus/ui/page.gleam`, `test/web_test.gleam`, `e2e/browser.spec.mjs`)**: Maintained `data-pinned="true"|"false"` on `#log` and live `.reasoning-body` in `autoscroll_js()`, asserted it in scroll e2e checks and `m3_page_autoscroll_script_test`. Also fixed a latent `thread_js()` race exposed by removing the 15s utility delay: `persist()` now ignores unrelated `childList` mutations when `data-selected` is unchanged (`if (id === lastId) return;`), preventing a utility title update from overwriting a pending `popstate` channel URL.
- **Direct BEAM boot (`e2e/lib.mjs`, `e2e/browser.spec.mjs`, `e2e/node.spec.mjs`)**: Added `ensureBeamBuilt` and `beamArgs` in `e2e/lib.mjs` to launch `erl -pa build/dev/erlang/*/ebin -noshell -eval "'nexus@@main':run('nexus')."` directly, eliminating concurrent `gleam run` build-lock contention, and updated `waitHealthy` to fail fast on premature exit and dump server logs on timeout.
- **Verification**: `gleam format --check src test`, `gleam build --warnings-as-errors`, `gleam test` (1355 passed, 0 failed), `node e2e/node.spec.mjs` (11/11 ok), `node e2e/browser.spec.mjs` (32 passed, 0 failed in 1m17s).
