---
# nexus-yv21
title: 'UI Wave 5: Dialog keyboard/ARIA, Thread Info telemetry, compaction, and Revoke safety'
status: completed
type: task
priority: high
tags:
    - ui
    - wave-5
created_at: 2026-12-02T22:14:38Z
updated_at: 2026-12-03T01:43:02Z
parent: nexus-y7m6
blocked_by:
    - nexus-o384
---

Harden both inspection dialogs (`tool_pop` and `info_pane`), elevate nexus's flagship KV-cache & compaction instrumentation, and protect destructive node/grant revocation.

**Files:** `src/nexus/ui.gleam`, `src/nexus/ui/page.gleam`
**Suggested Impeccable commands:** `/impeccable harden`, `/impeccable clarify`
**Findings covered:** `F1` (P0), `F28` (`tool_pop` header order + pane ages), `F22` (`tool_pop` Copy), `F5`, `F25`, `F6`, `F15`, `F23` (`"just now ago"` + env copy), `F20` (`env_loading`)

## Checklist

- [x] **F1 (P0) — Add modal ARIA, `Escape` close, focus trap, and focus restoration to dialogs:**
  - Add `aria-modal="true"` and `aria-labelledby` on both `tool_pop` and `info_pane` `<dialog>` elements.
  - Add a small static `dialog_js()` helper in `page.gleam` (matching `combobox_js`) to focus newly opened dialogs, trap Tab, trigger `.close.click()` on `Escape`, and restore focus to the triggering element on close.
- [x] **F28 (dialogs) — Align `tool_pop` header DOM order & live-age pane timestamps:** Put `<h2>` before `.close` in `tool_pop` (matching `info_pane`), and render channel `.age` / node `last_seen` via `<time data-epoch>`.
- [x] **F22 (`tool_pop`) — Add Copy buttons to tool payloads:** Add delegated `Copy` buttons beside `Script`/`Arguments` and `Result` headings inside `tool_pop`.
- [x] **F5 + F25 — Surface KV-cache telemetry & manual `/compact`:**
  - Make `#context-usage` interactive (clicking opens Thread Info `Details` / Context section).
  - Add a `Context & Cache` row in `info_pane` `Details` showing usage, last prompt tokens, and KV-cache hit rate (no longer trapped in a hover-only `title`), plus thread tags. *(Split frozen toolset display into follow-up bean `nexus-vrba` to keep `ThreadSummary`/store schemas untouched in Wave 5.)*
  - Add a clickable `Compact context` action in Thread Info and a concise `/compact [focus]` tip when context reaches ≥80% warning.
- [x] **F6 — Confirm & indicate pending state on `Revoke` (nodes & pairing grants):** Style `Revoke` with `.danger`, add inline 2-step confirmation (`Revoke? [Revoke now] [Cancel]`), disable with `"Revoking…"` while in flight, and note `"Takes effect on next disconnect"` on active rostered nodes.
- [x] **F15 — Fix color-only channel running dots & ARIA:** Use distinct `●`/`○` glyphs + visible `"running"` pill when active, add `aria-hidden="true"` to decorative glyphs/chevrons, and include running/archived status in channel button `aria-label`s.
- [x] **F23 (Thread Info) — Fix `"just now ago"` bug & normalize Environments copy:** Replace `rel_time(...) <> " ago"` (`ui.gleam:3933`) with `time_stamp(Some(summary.created_at))`, and normalize copy (`"Paired (disconnected)"`, `"Credentials revoked"`, `"Pairing…"`).
- [x] **F20 (`env_loading`) — Add loading state for Thread Info Environments:** Track `env_loading: Bool` while `env_load_effect` fetches paired nodes/grants so the list doesn't flash empty before populating.
- [x] **Verify:** Run `gleam test` and verify Escape/Tab modal behavior, Copy buttons, Context/Compaction UI, and Revoke confirmation live.

## Summary of Changes

- **Dialog modal ARIA, Escape/Tab focus trap, and focus restoration (`F1`)**: Added `aria-modal="true"`, `aria-labelledby`, heading IDs (`#tool-pop-title`, `#info-pop-title`), and `aria-hidden="true"` backdrop layers on both `tool_pop` and `info_pane`, made both dialogs mutually exclusive in `update`, and added static `dialog_js()` in `src/nexus/ui/page.gleam` to focus newly opened dialogs, trap `Tab`/`Shift+Tab`, close via `.close.click()` on `Escape`, and restore focus to the triggering element on close.
- **Dialog header order, payload Copy buttons, and live-aging timestamps (`F28`, `F22`)**: Reordered `tool_pop` header so `<h2>` precedes `.close` (matching `info_pane`), added delegated `Copy` buttons (`[data-tool-copy]`) beside `Script`/`Arguments` and `Result` headings wired into `pairing_js()`, and rendered channel `.age` (`<time data-epoch data-compact="true">`), node `last_seen_at`, and thread `Created` via `<time data-epoch>`.
- **Interactive `#context-usage`, KV-cache telemetry, tags, and manual compaction (`F5`, `F25`)**: Converted `#context-usage` into an interactive button that opens Thread Info, surfaced exact token occupancy, last prompt tokens, KV-cache hit rate (`context_usage_detail` / `cache_telemetry_detail`), and thread tags in `info_pane` `Details`, added `#compact-context` (`PaneCompactRequested` / `PaneCompactAccepted`, preserving unsent composer drafts), and added a concise `/compact [focus]` tip at ≥80% usage in both Thread Info and composer hints. Split frozen toolset display into follow-up bean `nexus-vrba`.
- **2-step danger Revoke safety & in-flight state (`F6`)**: Styled node and grant `Revoke` buttons with `.danger`, added inline `Revoke? [Revoke now] [Cancel]` confirmation (`NodeRevokeArmed` / `GrantRevokeArmed` / `RevokeCancelled`), displayed `"Takes effect on next disconnect"` on active rostered nodes, and disabled revoking controls with `"Revoking…"` (`env_revoking`) while blocking overlapping mints until the self-refresh lands.
- **Channel status accessibility, copy normalization, and `env_loading` (`F15`, `F23`, `F20`)**: Updated channel rows with distinct `●`/`○` glyphs (`aria-hidden="true"`), visible `"running"` pills, decorative chevron `aria-hidden="true"`, and full running/archived status in button `aria-label`s; fixed `"just now ago"` via `time_stamp(Some(summary.created_at))`; normalized Environments copy to `"Paired (disconnected)"`, `"Credentials revoked"`, and `"Pairing…"`; and added `env_loading: Bool` so opening Thread Info shows `"Loading environments…"` / `"Loading…"` while store reads are in flight.
- **Tests**: Updated existing dialog/env assertions and added Wave 5 coverage in `test/ui_test.gleam` and `test/web_test.gleam` (1263 passed, 0 failures; `gleam format --check`, `gleam check`, and inline JS syntax check all green).
- **Open Code Review fixes**: Serialized environment revocations via `env_revoking: Option(EnvRevoke)` (gating `NodeRevokeArmed`/`GrantRevokeArmed`/`NodeRevokeRequested`/`GrantRevokeRequested` and disabling other rows' `Revoke` buttons while one revoke is in flight) so overlapping revokes cannot drop earlier self-refreshes; gated `GrantMintRequested` and `#pair-tui` on `env_loading == False` so minting during pane load cannot bump `env_generation` and drop the initial `EnvLoaded`.
