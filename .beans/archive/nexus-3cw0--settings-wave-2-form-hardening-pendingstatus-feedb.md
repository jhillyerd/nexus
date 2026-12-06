---
# nexus-3cw0
title: 'Settings Wave 2: Form hardening, pending/status feedback, and offline safety'
status: completed
type: task
priority: high
tags:
    - ui
    - settings
    - wave-2
created_at: 2026-12-04T06:47:05Z
updated_at: 2026-12-04T22:57:02Z
parent: nexus-2znt
blocked_by:
    - nexus-nb9x
---

Harden Settings forms and mutations against stale cancel state, double-submits, silent saves, and offline drops (`F2`, `F5`, `F7`, `F11`).

## Checklist
- [x] Add generation keys (`edit_provider_gen` / `edit_bot_gen`) bumped on dialog cancel/close/save/tab-switch so Cancel guarantees clean DOM reset (`F2`)
- [x] Add `pending_op` in-flight state (`disabled`, `aria-busy="true"`, "Saving…" / "Deleting…") and polite `role="status"` confirmation notices on CRUD success (`F5`)
- [x] Move `#offline-banner-settings` in-flow at top of `.settings-body` with Settings-specific copy, dim controls while offline, and block form submits in `indicator_js` (`F7`)
- [x] Wire Escape dismiss and focus management for inline `.confirm-delete` and guard `thread_js` `popstate` while in SettingsView (`F11` inline confirm & navigation; distinct from Wave 1 dialog `F11`)
- [x] Add/update offline UI regression tests (`gleam test`)

## Summary of Changes

- **Form DOM reset (`F2`)**: Added `edit_provider_gen` and `edit_bot_gen` generation keys (and rotated `add_provider_form_gen` / `add_bot_form_gen` + model drafts on cancel/close/tab-switch) in `src/nexus/ui/settings.gleam`, keying every uncontrolled input across Edit Provider and all Edit Bot tabs (`General`, degraded `Tools`, `Workspace`) so Cancel/Close/Save/Tab-switch guarantees clean DOM reset while validation failures preserve typed inputs.
- **In-flight mutation guards & polite status notices (`F5`)**: Added `PendingOp` / `pending_op` in `src/nexus/ui/settings.gleam` to drop duplicate mutations, disable active triggers with `aria-busy="true"` and `"Saving…"` / `"Deleting…"`, and render a dismissible polite `role="status"` (`aria-live="polite"`) `#settings-status` confirmation notice on Provider/Bot CRUD success (XSS-safe text nodes, cleared on dismiss/error/tab-switch/leaving SettingsView).
- **In-flow offline banner & submit safety (`F7`)**: Moved `#offline-banner-settings` out of `ui.gleam`'s fixed overlay into the top of `.settings-body` in `src/nexus/ui/settings.gleam` with Settings-specific copy (`"Disconnected from nexus — reconnecting… Settings changes are paused."`), dimmed Settings controls via CSS while `#app[data-offline="true"]`, disabled/restored Settings buttons via `data-offline-disabled`, and extended `indicator_js()` capture-phase `submit` blocking to `.provider-form` / `#settings-page`.
- **Inline `.confirm-delete` keyboard/focus & SettingsView `popstate` guard (`F11`)**: Extended `inline_focus_js()` in `src/nexus/ui/page.gleam` to focus the non-destructive `Keep` button (`[data-confirm-cancel]`) on open, restore focus to the row's Delete trigger on close, and dismiss via `Escape` without conflicting with dialogs/comboboxes/inline-editors; guarded `thread_js()` `popstate`, retry expiry, and `persist()` with `inSettings()` (`#layout.settings-mode`).
- **Regression tests**: Added Settings Wave 2 UI and page-shell regression tests in `test/ui_test.gleam` and `test/web_test.gleam` (`1283 passed, no failures`).

- **OCR review hardening**: Added generation-guarded `pending_op_gen` / `PendingOpTimedOut` 10s watchdog and `rescue.rescue` wrapping on all 8 CRUD registry effects, extracted shared `stand_down_forms(state)` helper, made the `role="status"` live region always-mounted (`.settings-status-region`), disabled `Test` during `pending_op` and added `aria-busy` to `settings_danger_control`, and scoped `inline_focus_js`'s `.confirm-delete` Escape fallback away from typing inputs and unrelated rows.
