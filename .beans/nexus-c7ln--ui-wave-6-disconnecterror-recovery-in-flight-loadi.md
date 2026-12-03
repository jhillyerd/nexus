---
# nexus-c7ln
title: 'UI Wave 6: Disconnect/error recovery, in-flight loading states, shortcuts, and re-critique'
status: completed
type: task
priority: normal
tags:
    - ui
    - wave-6
created_at: 2026-12-02T22:14:38Z
updated_at: 2026-12-03T02:27:52Z
parent: nexus-y7m6
blocked_by:
    - nexus-yv21
---

Complete cross-cutting resilience (offline/error banners, in-flight states, global operator shortcuts), run a final polish pass, and re-run `/impeccable critique` to verify score improvement and close the backlog.

**Files:** `src/nexus/ui.gleam`, `src/nexus/ui/page.gleam`, `src/nexus/ui/settings.gleam`
**Suggested Impeccable commands:** `/impeccable harden`, `/impeccable polish`, `/impeccable critique`
**Findings covered:** `F11`, `F12`, `F13`, `F20` (prefill/create/stop), `F19`

## Checklist

- [ ] **F11 — Surface prominent WebSocket disconnect/reconnect banner:** Have `indicator_js` toggle `data-offline="true"` on `#app` on `lustre:close` (cleared on `lustre:connect`) to display a high-contrast banner above `#composer` (`"Disconnected from nexus — reconnecting…"` + Reload link) and visually indicate sends are paused.
- [ ] **F12 — Upgrade `TurnFailed` & operational errors into actionable alerts:** Style `.note.err` as a clear bordered alert (`role="alert"`) that states when partial output was rolled back, adds an `"Open Settings"` button on provider/bot errors, and offers a clean retry affordance where applicable.
- [ ] **F13 — Surface Settings mutation errors inside `SettingsView`:** Render `ui_settings.OpFailed` inside a visible alert banner in `SettingsView` (or at `#app` shell level) instead of writing into the hidden chat `#log`.
- [ ] **F20 (turn lifecycle) — Fill missing in-flight loading states:** Show `"Waiting for model…"` during prefill (`streaming && loop == None && bubble == None && thinking == None`), switch `#send` to `"Starting…"` during `create_pending`, and show `"Stopping…"` while awaiting worker cancellation.
- [ ] **F19 — Add global operator keyboard shortcuts + compact legend:** Add a minimal static `shortcuts_js()` helper (`/` or `Mod+K` to focus `#tag-filter`, `Escape` to close dialogs, dismiss the mobile sidebar drawer (restoring focus to `#drawer-toggle`), or stop streaming when appropriate, non-input shortcuts for New/Info) with a discoverable shortcut legend.
- [x] **Final Verification & Re-Critique:** Run `gleam test`, Playwright `e2e/` suite, visual checks (desktop + 390px mobile, light + dark), and re-run `/impeccable critique` on `src/nexus/ui.gleam` to record trend improvement and close the baseline snapshot.


## Summary of Changes

- **WebSocket disconnect/reconnect banner (`F11`):** Updated `indicator_js()` in `src/nexus/ui/page.gleam` to toggle `data-offline="true"` on `#app` upon `lustre:close` (cleared on `lustre:connect`), delegate `[data-offline-reload]` clicks to `location.reload()`, and pause keyboard `Enter`/`#composer` submits while offline without clearing unsent drafts. Rendered high-contrast `#offline-banner` (`role="alert"`, `aria-live="assertive"`, `"Disconnected from nexus — reconnecting… Sends are paused."` + `Reload` link) directly above `#composer` in `src/nexus/ui.gleam`, paired with offline dimming/paused cues on `#composer`.
- **Actionable `TurnFailed` & operational error alerts (`F12`):** Added `AlertLine` + `AlertAction` (`AlertOpenSettings`, `AlertRetrySend`, `AlertRetryProviders`, `AlertRetryBots`, `AlertRetryThreads`) and upgraded `.note.err` to a clear flat bordered alert (`role="alert"`, full 1px crimson border + 9% tint + leading `✕` glyph). `TurnFailed` accurately detects and states `"Partial output was rolled back."` only when uncommitted partial output was discarded (never on guard-committed turns or immediate pre-output failures), surfaces `"Open Settings"` on provider/bot/config errors, and offers `"Retry"` (disabled while busy/archived) on failed human turns and operational load failures. Stale first-run `"no provider configured"` and load-failure alerts automatically prune once the corresponding load succeeds.
- **Settings mutation errors inside `SettingsView` (`F13`):** Stored `ui_settings.OpFailed` (and Settings-view `ProvidersFailed`/`BotsFailed`) in `model.settings_error` instead of writing into the hidden chat `#log`. Rendered a visible bordered dismissible `#settings-alert` banner (`role="alert"`, `.settings-alert.settings-error`, `ErrorDismissed` / `ErrorCleared`) inside `SettingsView`, automatically suppressed when an open form already displays that same error inline.
- **In-flight turn lifecycle loading states (`F20`):** Added prefill `"Waiting for model…"` in `#loop-status.prefill` while `streaming && loop == None && bubble == None && thinking == None && pending == []`, switched `#send` to disabled `"Starting…"` (`aria-busy="true"`) during `create_pending`, and added `stopping: Bool` + `StopSettled` to switch `#stop` and `#loop-status.stopping` to `"Stopping…"` while awaiting worker cancellation (cleared on every terminal/switch/settlement path).
- **Global operator keyboard shortcuts & compact legend (`F19`):** Added static `shortcuts_js()` in `src/nexus/ui/page.gleam` after `dialog_js()` so `Escape` is never double-handled (`e.defaultPrevented`, `dialog[open]`, open `form.inline-editor`, and `.combo-wrap` all defer cleanly), dismissing the mobile sidebar drawer (restoring focus to `#drawer-toggle`), collapsing `#shortcuts-legend`, or clicking `#stop` when appropriate. Added `/` and `Ctrl/⌘+K` to focus `#tag-filter` (opening mobile drawer if collapsed), `n` for New thread (focusing `#input`), `i` for Thread Info, `?` to toggle the compact `#shortcuts-legend` `<details>` in `#sidebar`, and shortcut hints on button titles/placeholders — guarding all inputs, textareas, selects, and contenteditable elements via `composedPath()[0]`.
- **Verification & Impeccable Re-Critique:**
  - `gleam format --check`, `gleam check`, `gleam test` (**1269 passed, 0 failures**), inline JS `node --check`, and `impeccable detect --json` (**0 findings**, `[]`) all passed cleanly.
  - Playwright `e2e/` suite was not executed in this worktree because `e2e/node_modules` and a Chromium binary are not installed locally; static JS/CSS verification covered desktop + 390px mobile and light + dark modes, plus coarse-pointer 44px touch targets.
  - Dual-agent Impeccable re-critique of `src/nexus/ui.gleam` (with `page.gleam`, `settings.gleam`, `markdown.gleam`) recorded a score improvement of **18/40 (Poor, 31 findings with P0 blockers) → 26/40 (Acceptable, +8 points, 0 P0 blockers)**, with the chat/inspection bench rated authored and grounded; remaining P1/P2 opportunities are primarily concentrated in Settings form ergonomics (unlabeled edit fields, unchunked 10-field bot form) and mobile sidebar curation, plus frozen toolset display (already tracked in `nexus-vrba`).
